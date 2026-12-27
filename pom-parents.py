#!/usr/bin/env python3
"""
List the pom-scijava parent version of each Maven project, oldest first.

Each path is a POM, a project directory, or a directory to search for projects.
Projects with some other parent are omitted, as are submodules, since they
normally inherit from their enclosing project. The default path is the current
directory.
"""

import argparse
import os
import re
import sys
import xml.etree.ElementTree as ET
from pathlib import Path

SKIP_DIRS = {'node_modules', 'src', 'target'}


def find_poms(path):
    if path.is_file():
        yield path
    elif path.is_dir():
        for folder, dirs, files in os.walk(path):
            if 'pom.xml' in files:
                yield Path(folder, 'pom.xml')
                dirs.clear()
            dirs[:] = sorted(d for d in dirs
                             if d not in SKIP_DIRS and not d.startswith('.'))
    else:
        sys.exit(f'Error: no such file or directory: {path}')


def parent_version(pom, artifact_id):
    """Get the POM's parent version, or None if it has some other parent."""
    try:
        root = ET.parse(pom).getroot()
    except (ET.ParseError, OSError) as e:
        print(f'[WARNING] {pom}: {e}', file=sys.stderr)
        return None
    # Note: Old POMs may lack the namespace, hence the wildcard.
    if root.findtext('{*}parent/{*}artifactId', '').strip() != artifact_id:
        return None
    return root.findtext('{*}parent/{*}version', '').strip()


def version_key(version):
    """Sort numerically, with prereleases (e.g. SNAPSHOTs) before releases."""
    base, _, qualifier = version.partition('-')
    return [int(n) for n in re.findall(r'\d+', base)], not qualifier, qualifier


def main():
    parser = argparse.ArgumentParser(
        description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('paths', nargs='*', default=['.'], metavar='path',
                        help='POM, project, or directory of projects (default: .)')
    parser.add_argument('-a', '--artifact', default='pom-scijava', metavar='ID',
                        help='parent artifactId to look for (default: pom-scijava)')
    args = parser.parse_args()

    poms = dict.fromkeys(pom for path in args.paths for pom in find_poms(Path(path)))
    versions = {pom: parent_version(pom, args.artifact) for pom in poms}
    found = [(v, pom) for pom, v in versions.items() if v is not None]
    for version, pom in sorted(found, key=lambda f: (version_key(f[0]), f[1])):
        print(f'{version}\t{pom.parent if pom.name == "pom.xml" else pom}')
    return 0 if found else 1


if __name__ == '__main__':
    try:
        sys.exit(main())
    except BrokenPipeError:
        # Note: Avoids a traceback when piping to e.g. head.
        os.dup2(os.open(os.devnull, os.O_WRONLY), sys.stdout.fileno())
        sys.exit(1)
