Create some projects:

  $ pom() {
  >   mkdir -p "$1"
  >   echo "<project xmlns=\"http://maven.apache.org/POM/4.0.0\"><parent><groupId>org.scijava</groupId><artifactId>$2</artifactId><version>$3</version></parent></project>" > "$1/pom.xml"
  > }
  $ pom a pom-scijava 45.1.0
  $ pom a/module pom-scijava 1.0
  $ pom b pom-scijava 9.0.0
  $ pom c pom-scijava 45.1.0-SNAPSHOT
  $ pom d pom-scijava-base 20.0.0

  $ "$TESTDIR/../pom-parents.py"
  9.0.0\tb (esc)
  45.1.0-SNAPSHOT\tc (esc)
  45.1.0\ta (esc)
  $ "$TESTDIR/../pom-parents.py" -a pom-scijava-base a d
  20.0.0\td (esc)
  $ "$TESTDIR/../pom-parents.py" d
  [1]
