Create a repository:

  $ export GIT_CONFIG_GLOBAL=/dev/null GIT_EDITOR=true
  $ export GIT_AUTHOR_NAME=A GIT_AUTHOR_EMAIL=a@example.org
  $ export GIT_COMMITTER_NAME=A GIT_COMMITTER_EMAIL=a@example.org
  $ git init -q repo 2>/dev/null
  $ cd repo
  $ pom() { printf '<%s.version>%s</>\n' "$@" > pom.xml; }
  $ pom foo 1.0 bar 2.0 baz 3.0 same 1
  $ echo hi > other.txt
  $ git add .
  $ git commit -q -m Initial

Nothing to commit:

  $ "$TESTDIR/../bom-commit.py"
  No changes found in pom.xml
  [1]
  $ echo hello >> pom.xml
  $ "$TESTDIR/../bom-commit.py"
  No version changes found
  [1]

Preview:

  $ pom foo 1.1 baz '${foo.version}' same 1 new 4.0
  $ "$TESTDIR/../bom-commit.py" -n
  * foo: 1.0 -> 1.1
  * bar (removed)
  * baz (removed)
  * new: 4.0
  $ pom foo 1.1 baz 3.0 same 1 new 4.0
  $ git diff | "$TESTDIR/../bom-commit.py" -d -
  * foo: 1.0 -> 1.1
  * bar (removed)
  * new: 4.0

Commit unstaged changes, leaving out other staged files:

  $ echo bye > other.txt
  $ git add other.txt
  $ "$TESTDIR/../bom-commit.py" > /dev/null
  $ git log -1 --format=%B --name-only
  Update component versions
  
  * foo: 1.0 -> 1.1
  * bar (removed)
  * new: 4.0
  
  
  pom.xml
  $ git status --short
  M  other.txt

Commit staged changes only:

  $ pom foo 1.2 baz 3.0 same 1 new 4.0
  $ git add pom.xml
  $ pom foo 1.3 baz 3.0 same 1 new 4.0
  $ "$TESTDIR/../bom-commit.py" > /dev/null
  $ git log -1 --format=%b
  * foo: 1.1 -> 1.2
  
  $ git status --short
   M pom.xml
