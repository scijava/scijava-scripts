#!/usr/bin/env python3
"""
List, search and check the developers and contributors declared in Maven POMs.

SciJava-style POMs identify each person by GitHub ID, given by <id> for
developers, and <properties><id> for contributors. Each person's roles are
declared per project; the rest (name, URL, etc.) should agree everywhere.

Each path is a POM, a project directory, or a directory to search for projects.
Submodules are included. The default path is the current directory.
"""

import argparse
import os
import re
import sys
import xml.etree.ElementTree as ET
from collections import Counter, defaultdict
from dataclasses import dataclass
from pathlib import Path
from xml.sax.saxutils import escape

FIELDS = ('name', 'email', 'url', 'organization', 'organizationUrl', 'timezone')
SKIP_DIRS = {'node_modules', 'src', 'target'}


@dataclass
class Person:
    kind: str  # developer or contributor
    id: str
    fields: dict
    roles: list
    project: 'Project'

    @property
    def name(self):
        return self.fields.get('name', '')


@dataclass
class Project:
    pom: Path
    ga: str
    people: list


# -- POM parsing --

def warn(message):
    print(f'[WARNING] {message}', file=sys.stderr)


def tag(el):
    """Get an element's tag name without its namespace."""
    # Note: Comments and processing instructions have non-string tags.
    return el.tag.rsplit('}', 1)[-1] if isinstance(el.tag, str) else ''


def child(el, *names):
    """Follow a chain of child element names, returning None if absent."""
    for name in names:
        el = next((c for c in el if tag(c) == name), None)
        if el is None:
            return None
    return el


def text(el, *names):
    """Get the whitespace-normalized text at a chain of child elements."""
    el = child(el, *names)
    return '' if el is None else ' '.join((el.text or '').split())


def children(el, *names):
    el = child(el, *names)
    return [] if el is None else [c for c in el if tag(c)]


def parse_people(root, project):
    for kind in ('developer', 'contributor'):
        for el in children(root, f'{kind}s'):
            if tag(el) != kind:
                continue
            pid = text(el, 'id') or text(el, 'properties', 'id')
            fields = {f: text(el, f) for f in FIELDS if text(el, f)}
            # Note: SciJava POMs with no contributors have one named "None",
            # to satisfy the enforcer rule requiring a contributors section.
            if not pid and fields.get('name', 'none').lower() == 'none':
                continue
            roles = [' '.join((r.text or '').split()) for r in children(el, 'roles')]
            yield Person(kind, pid, fields, [r for r in roles if r], project)


def load(pom, projects):
    """Load the given POM and its submodules into the projects dict."""
    key = pom.resolve()
    if key in projects:
        return
    try:
        root = ET.parse(pom).getroot()
    except (ET.ParseError, OSError) as e:
        warn(f'{display(pom)}: {e}')
        return
    group = text(root, 'groupId') or text(root, 'parent', 'groupId')
    project = Project(pom, f'{group}:{text(root, "artifactId")}', [])
    project.people.extend(parse_people(root, project))
    projects[key] = project

    module_lists = [children(root, 'modules')]
    module_lists += [children(p, 'modules') for p in children(root, 'profiles')]
    for module in (m for modules in module_lists for m in modules):
        path = pom.parent / (module.text or '').strip()
        if path.is_dir():
            path /= 'pom.xml'
        if path.is_file():
            load(path, projects)


def load_all(paths):
    projects = {}
    for path in map(Path, paths):
        if path.is_file():
            load(path, projects)
        elif path.is_dir():
            for folder, dirs, files in os.walk(path):
                if 'pom.xml' in files:
                    load(Path(folder, 'pom.xml'), projects)
                    # Note: Anything deeper that matters is a declared module.
                    dirs.clear()
                dirs[:] = sorted(d for d in dirs
                                 if d not in SKIP_DIRS and not d.startswith('.'))
        else:
            sys.exit(f'Error: no such file or directory: {path}')
    if not projects:
        sys.exit('Error: no POMs found')
    return list(projects.values())


# -- Output helpers --

def display(path):
    """Shorten a path for display, relative to the current or home directory."""
    path = Path(os.path.abspath(path))
    for base, prefix in ((Path.cwd(), ''), (Path.home(), '~/')):
        if path.is_relative_to(base):
            return prefix + str(path.relative_to(base))
    return str(path)


def print_table(rows):
    widths = [max(map(len, column)) for column in zip(*rows)]
    for row in rows:
        print('  ' + '  '.join(c.ljust(w) for c, w in zip(row, widths)).rstrip())


def matches(person, args):
    return (
        (not args.person or any(p.search(s) for p in args.person
                                for s in (person.id, person.name)))
        and (not getattr(args, 'role', None)
             or any(r.lower() in args.role for r in person.roles))
        and (not getattr(args, 'kind', None) or person.kind == args.kind)
    )


def by_id(people):
    """Group people by ID. GitHub IDs are case-insensitive."""
    groups = defaultdict(list)
    for p in people:
        if p.id:
            groups[p.id.lower()].append(p)
    return groups


def is_people_page(value, pid):
    return value.lower() == f'https://imagej.net/people/{pid}'.lower()


def rank(counts, pid):
    """Sort values from most to least preferred, given how often each is used.

    More common values are better, except that the person's imagej.net/people
    page beats any other URL, because many POMs still have outdated URLs.
    """
    return sorted(counts, key=lambda v: (not v, not is_people_page(v, pid), -counts[v], v))


def preferred(group, field):
    """Get the preferred value of an ID or field among one person's entries."""
    values = Counter(p.id if field == 'id' else p.fields.get(field, '') for p in group)
    return rank(values, group[0].id)[0]


# -- Commands --

def cmd_list(projects, args):
    people = [p for project in projects for p in project.people if matches(p, args)]
    groups = defaultdict(list)
    for p in people:
        key = p.project.pom if args.group == 'project' else (p.id or p.name).lower()
        groups[key].append(p)

    if args.group == 'person':
        groups = dict(sorted(groups.items()))
    for i, group in enumerate(groups.values()):
        if i:
            print()
        first = group[0]
        if args.group == 'project':
            print(f'{first.project.ga} ({display(first.project.pom)})')
            print_table([(p.kind, p.id or '-', p.name, ', '.join(p.roles)) for p in group])
        else:
            print(f'{preferred(group, "name")} [{preferred(group, "id") or "no ID"}]')
            print_table([(p.kind, p.project.ga, ', '.join(p.roles)) for p in group])
    return 0 if people else 1


def print_variants(title, variants, pid=''):
    """Print each variant, best first, and the POMs of all but the best one.

    When there is no clear best variant, the POMs of every variant are listed.
    """
    print(f'  {title}:')
    counts = {value: len(people) for value, people in variants.items()}
    ranked = rank(counts, pid)
    clear = (not ranked[1] or is_people_page(ranked[0], pid)
             or counts[ranked[0]] > counts[ranked[1]])
    for i, value in enumerate(ranked):
        print(f'    {counts[value]}x {value or "(missing)"}')
        if i or not clear:
            for pom in sorted({display(p.project.pom) for p in variants[value]}):
                print(f'         {pom}')


def cmd_check(projects, args):
    people = [p for project in projects for p in project.people]
    problems = 0

    # Same ID, different metadata.
    for _, group in sorted(by_id(people).items()):
        if not any(matches(p, args) for p in group):
            continue
        conflicts = []
        for field in ('id',) + FIELDS:
            variants = defaultdict(list)
            for p in group:
                variants[p.id if field == 'id' else p.fields.get(field, '')].append(p)
            if not args.missing:
                variants.pop('', None)
            if len(variants) > 1:
                conflicts.append((field, variants))
        if conflicts:
            print(f'{preferred(group, "name")} [{preferred(group, "id")}]')
            for field, variants in conflicts:
                print_variants(field, variants, group[0].id)
            print()
            problems += 1

    # Same name, different or missing ID.
    ids = {key: preferred(group, 'id') for key, group in by_id(people).items()}
    names = defaultdict(list)
    for p in people:
        if p.name:
            names[p.name.lower()].append(p)
    for _, group in sorted(names.items()):
        variants = defaultdict(list)
        for p in group:
            variants[ids.get(p.id.lower(), '')].append(p)
        if len(variants) > 1 and any(matches(p, args) for p in group):
            print(group[0].name)
            print_variants('IDs for this name', variants)
            print()
            problems += 1

    # Note: Keeps the summary last when stdout and stderr go to the same place.
    sys.stdout.flush()
    print(f'{len(projects)} POMs checked; {problems} discrepancies found', file=sys.stderr)
    return 1 if problems else 0


def cmd_xml(projects, args):
    people = [p for project in projects for p in project.people]
    groups = [g for _, g in sorted(by_id(people).items())
              if any(matches(p, args) for p in g)]
    for kind in [args.kind] if args.kind else ['developer', 'contributor']:
        print(f'\t<{kind}s>')
        for group in groups:
            pid = preferred(group, 'id')
            lines = []
            if kind == 'developer':
                lines.append(f'<id>{escape(pid)}</id>')
            for field in FIELDS:
                value = preferred(group, field)
                # Note: Everyone should have a name and URL, but the other
                # fields are included only if most POMs include them.
                present = sum(field in p.fields for p in group)
                if value and (field in ('name', 'url') or present > len(group) / 2):
                    lines.append(f'<{field}>{escape(value)}</{field}>')
            if kind == 'contributor':
                lines.append(f'<properties><id>{escape(pid)}</id></properties>')
            print(f'\t\t<{kind}>')
            for line in lines:
                print(f'\t\t\t{line}')
            print(f'\t\t</{kind}>')
        print(f'\t</{kind}s>')
    return 0 if groups else 1


# -- Main --

def regex(s):
    try:
        return re.compile(s, re.IGNORECASE)
    except re.error as e:
        raise argparse.ArgumentTypeError(f'invalid regex {s!r}: {e}')


def main():
    parser = argparse.ArgumentParser(
        description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    commands = parser.add_subparsers(dest='command', required=True, metavar='command')

    def command(name, func, summary, detail=''):
        sub = commands.add_parser(name, help=summary, description=f'{summary}. {detail}')
        sub.set_defaults(func=func)
        sub.add_argument('paths', nargs='*', default=['.'], metavar='path',
                         help='POM, project, or directory of projects (default: .)')
        sub.add_argument('-p', '--person', action='append', type=regex, metavar='REGEX',
                         help='only people whose ID or name matches; repeatable')
        return sub

    def kind_options(sub):
        group = sub.add_mutually_exclusive_group()
        group.add_argument('-d', '--developers', dest='kind', action='store_const',
                           const='developer', help='only developers')
        group.add_argument('-c', '--contributors', dest='kind', action='store_const',
                           const='contributor', help='only contributors')

    sub = command('list', cmd_list, 'List people and their roles',
                  'Exits with code 1 if nobody matches.')
    sub.add_argument('-r', '--role', action='append', type=str.lower,
                     help='only people with this role; repeatable, matching any')
    sub.add_argument('-g', '--group', choices=('project', 'person'), default='project',
                     help='how to group the results (default: project)')
    kind_options(sub)

    sub = command('check', cmd_check, 'Report people whose metadata differs between POMs',
                  'Exits with code 1 if there are discrepancies.')
    sub.add_argument('-m', '--missing', action='store_true',
                     help='also report fields present in some POMs but not others')

    sub = command('xml', cmd_xml, 'Print blocks to paste into a POM, without roles',
                  "Uses each person's preferred metadata, i.e. the values which "
                  'the check command shows first.')
    kind_options(sub)

    args = parser.parse_args()
    return args.func(load_all(args.paths), args)


if __name__ == '__main__':
    try:
        sys.exit(main())
    except BrokenPipeError:
        # Note: Avoids a traceback when piping to e.g. head.
        os.dup2(os.open(os.devnull, os.O_WRONLY), sys.stdout.fileno())
        sys.exit(1)
