#!/usr/bin/env python3
"""
Commit version property changes in a POM, with a generated commit message.

The message has one bullet per changed <component.version> property:

  * component: OLD -> NEW

If the POM has staged changes, commits what is staged. Otherwise, commits the
POM's unstaged changes, and nothing else. The message is opened in your editor
for review first.
"""

import argparse
import re
import subprocess
import sys

PROPERTY = re.compile(r'<([A-Za-z0-9_.-]+)\.version>([^<]+)</')


def git_diff(pom, *options):
    result = subprocess.run(
        ['git', 'diff', '--no-color', '--no-ext-diff', *options, '--', pom],
        check=False, stdout=subprocess.PIPE, text=True)
    if result.returncode:
        sys.exit(result.returncode)
    return result.stdout


def bullets(diff):
    """Describe each version property changed by the given unified diff."""
    old, new = {}, {}
    names = {}  # Note: A dict rather than a set, to retain the order.
    for line in diff.splitlines():
        if line.startswith(('---', '+++')) or not line.startswith(('-', '+')):
            continue
        m = PROPERTY.search(line)
        if not m or m.group(2).strip().startswith('${'):
            continue
        name, version = m.group(1), m.group(2).strip()
        names[name] = True
        (old if line.startswith('-') else new)[name] = version

    for name in names:
        if name not in new:
            yield f'* {name} (removed)'
        elif name not in old:
            yield f'* {name}: {new[name]}'
        elif old[name] != new[name]:
            yield f'* {name}: {old[name]} -> {new[name]}'


def main():
    parser = argparse.ArgumentParser(
        description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('pom', nargs='?', default='pom.xml',
                        help='POM to commit (default: pom.xml)')
    parser.add_argument('-n', '--dry-run', action='store_true',
                        help='print the bullets without committing')
    parser.add_argument('-d', '--diff', type=argparse.FileType(), metavar='FILE',
                        help='print the bullets for an existing diff, or - for stdin')
    args = parser.parse_args()

    commit_args = []
    if args.diff:
        diff = args.diff.read()
    else:
        diff = git_diff(args.pom, '--cached')
        if not diff:
            diff = git_diff(args.pom)
            # Note: Leaves out any other files which are staged.
            commit_args = ['--', args.pom]
        if not diff:
            sys.exit(f'No changes found in {args.pom}')

    lines = '\n'.join(bullets(diff))
    if not lines:
        sys.exit('No version changes found')
    if args.dry_run or args.diff:
        print(lines)
        return 0
    message = f'Update component versions\n\n{lines}\n'
    result = subprocess.run(['git', 'commit', '--edit', '-m', message, *commit_args], check=False)
    return result.returncode


if __name__ == '__main__':
    sys.exit(main())
