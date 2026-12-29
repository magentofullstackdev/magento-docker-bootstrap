#!/usr/bin/env python3
"""Compare the compatibility matrix with what upstream publishes.

    make check-matrix

For every Magento / MageOS release in dockerimages/bin/init.sh it reads the
"php" requirement of the published product package and reports:

    ERROR  the matrix offers a PHP version the release does not accept,
           or names a release that upstream does not have
    NEW    a stable release upstream that the matrix does not know
    note   things to look at, not faults (a newer patch, a pre-release of
           a new line, a PHP version upstream accepts and the matrix
           leaves out)

Exit code 1 on ERROR or NEW, so the weekly CI job turns red when the matrix
needs a look. Sources, both public and without credentials:

    https://repo.mage-os.org/    mage-os/product-community-edition
    https://mirror.mage-os.org/  magento/product-community-edition

Needs python3 (standard library only) and network access.
"""
import json
import re
import subprocess
import sys
import urllib.request
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
SOURCES = {
    "mageos": "https://repo.mage-os.org/p2/mage-os/product-community-edition.json",
    "magento": "https://mirror.mage-os.org/p2/magento/product-community-edition.json",
}
# PHP minors the bootstrap can build an image for.
KNOWN_PHP = ["8.1", "8.2", "8.3", "8.4", "8.5"]


def matrix():
    """{flavour: {release: [php, ...]}} as init.sh defines it."""
    out = subprocess.run(
        ["bash", str(REPO_ROOT / "dockerimages/bin/init.sh"), "--dump-matrix"],
        check=True, capture_output=True, text=True,
    ).stdout
    result = {}
    for line in out.splitlines():
        flavour, release, *php = line.split()
        result.setdefault(flavour, {})[release] = php
    return result


def published(url):
    """{version: php constraint} of one product package."""
    request = urllib.request.Request(url, headers={"User-Agent": "check-matrix (python-urllib)"})
    with urllib.request.urlopen(request, timeout=60) as response:
        data = json.load(response)
    versions = next(iter(data["packages"].values()))
    result, current = {}, {}
    for entry in versions:
        # Composer's minified metadata only repeats the keys that changed.
        if data.get("minified"):
            for key, value in entry.items():
                if value == "__unset":
                    current.pop(key, None)
                else:
                    current[key] = value
            entry = dict(current)
        require = entry.get("require")
        result[entry["version"]] = require.get("php", "") if isinstance(require, dict) else ""
    return result


def accepts(constraint, php):
    """Does a Composer constraint such as "~8.3.0||~8.4.0" accept PHP 8.4?"""
    major, minor = (int(part) for part in php.split("."))
    for alternative in re.split(r"\s*\|\|?\s*", constraint.strip()):
        fits = True
        for part in re.split(r"[\s,]+", alternative.strip()):
            match = re.fullmatch(r"(~|\^|>=|<=|>|<|=)?\s*v?(\d+)(?:\.(\d+|\*))?(?:\.(\d+|\*))?", part)
            if not match:
                fits = False
                break
            op, a, b, c = match.group(1) or "=", int(match.group(2)), match.group(3), match.group(4)
            b_num = int(b) if b not in (None, "*") else None
            here, there = (major, minor), (a, b_num if b_num is not None else 0)
            if op == "~" and c is not None:        # ~8.3.0: this minor only
                fits = fits and here == there
            elif op in ("~", "^"):                 # ~8.3, ^8.3: this minor up to the next major
                fits = fits and major == a and minor >= there[1]
            elif op == ">=":
                fits = fits and here >= there
            elif op == ">":
                fits = fits and here > there
            elif op == "<=":
                fits = fits and here <= there
            elif op == "<":
                fits = fits and here < there
            else:                                  # 8.3.*, 8.3, 8.*
                fits = fits and major == a and (b_num is None or minor == b_num)
        if fits:
            return True
    return False


def key(version):
    """Sort key: 2.4.8 < 2.4.8-p1 < 2.4.8-p10; pre-releases before the release."""
    base, _, suffix = version.partition("-")
    numbers = tuple(int(n) for n in base.split("."))
    patch = re.fullmatch(r"p(\d+)", suffix)
    if not suffix:
        return numbers + (1, 0)
    if patch:
        return numbers + (1, int(patch.group(1)))
    return numbers + (0, 0)


def stable(version):
    return re.fullmatch(r"\d+(\.\d+)*(-p\d+)?", version) is not None


def main():
    errors, new, notes = [], [], []
    wanted = matrix()
    for flavour, url in SOURCES.items():
        releases = wanted.get(flavour, {})
        try:
            upstream = published(url)
        except Exception as exc:  # network, or a format this script does not know
            errors.append(f"{flavour}: {url} could not be read ({exc})")
            continue
        newest_known = max(releases, key=key)
        for release, php_list in sorted(releases.items(), key=lambda item: key(item[0])):
            if flavour == "magento":
                # A matrix key is a release line; Composer installs its newest patch.
                line = [v for v in upstream if stable(v) and (v == release or v.startswith(release + "-p"))]
                version = max(line, key=key) if line else None
            else:
                version = release if release in upstream else None
            if version is None:
                errors.append(f"{flavour} {release}: not published upstream")
                continue
            constraint = upstream[version]
            for php in php_list:
                if not accepts(constraint, php):
                    errors.append(f"{flavour} {release}: the matrix offers PHP {php}, {version} requires \"{constraint}\"")
            extra = [php for php in KNOWN_PHP if php not in php_list and accepts(constraint, php)]
            if extra:
                notes.append(f"{flavour} {release}: {version} also accepts PHP {', '.join(extra)} (\"{constraint}\"); left out of the matrix")
            if flavour == "magento" and version != release:
                notes.append(f"{flavour} {release}: newest patch is {version}")
        for version in sorted(upstream, key=key):
            line = version.split("-")[0]
            if key(line) <= key(newest_known):
                continue
            if stable(version):
                if flavour == "magento" and version != line:
                    continue  # a patch of a line reported once, by its first release
                new.append(f"{flavour} {version} is published and not in the matrix")
            elif not any(stable(v) and v.split("-")[0] == line for v in upstream):
                notes.append(f"{flavour} {version}: pre-release of a line the matrix does not have yet")

    for text in errors:
        print(f"ERROR  {text}")
    for text in new:
        print(f"NEW    {text}")
    for text in notes:
        print(f"note   {text}")
    rows = sum(len(releases) for releases in wanted.values())
    if errors or new:
        print(f"\n{len(errors)} error(s), {len(new)} new release(s): dockerimages/bin/init.sh needs a look "
              f"(and the presets, the README badges and CLAUDE.md with it).")
        return 1
    print(f"\nmatrix agrees with upstream: {rows} releases checked")
    return 0


if __name__ == "__main__":
    sys.exit(main())
