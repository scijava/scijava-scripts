Create some projects, one of them with a module:

  $ pom() {
  >   mkdir -p "$1"
  >   echo "<project xmlns=\"http://maven.apache.org/POM/4.0.0\"><groupId>org.example</groupId><artifactId>${1##*/}</artifactId>$2</project>" > "$1/pom.xml"
  > }
  $ ada='<id>ada</id><name>Ada L</name>'
  $ people=https://imagej.net/people
  $ pom one "<developers><!-- Hi --><developer>$ada<url>https://imagej.net/User:Ada</url><roles><role>lead</role><role>founder</role></roles></developer></developers><contributors><contributor><name>None</name></contributor></contributors>"
  $ pom two "<modules><module>sub</module></modules><developers><developer>$ada<url>https://imagej.net/User:Ada</url></developer></developers><contributors><contributor><name>Bob &amp; Co</name><properties><id>bob</id></properties></contributor></contributors>"
  $ pom two/sub "<developers><developer><id>Ada</id><name>Ada L</name><url>$people/ada</url><email>ada@example.org</email><roles><role>support</role></roles></developer></developers><contributors><contributor><name>Bob &amp; Co</name></contributor></contributors>"
  $ pom two/undeclared "<developers><developer><id>eve</id></developer></developers>"

List people:

  $ "$TESTDIR/../pom-team.py" list
  org.example:one (one/pom.xml)
    developer  ada  Ada L  lead, founder
  
  org.example:two (two/pom.xml)
    developer    ada  Ada L
    contributor  bob  Bob & Co
  
  org.example:sub (two/sub/pom.xml)
    developer    Ada  Ada L     support
    contributor  -    Bob & Co
  $ "$TESTDIR/../pom-team.py" list -g person -p ADA -r lead -r support
  Ada L [Ada]
    developer  org.example:one  lead, founder
    developer  org.example:sub  support
  $ "$TESTDIR/../pom-team.py" list -c -p ada
  [1]

Check for discrepancies:

  $ "$TESTDIR/../pom-team.py" check
  Ada L [ada]
    id:
      2x ada
      1x Ada
           two/sub/pom.xml
    url:
      1x https://imagej.net/people/ada
      2x https://imagej.net/User:Ada
           one/pom.xml
           two/pom.xml
  
  Bob & Co
    IDs for this name:
      1x bob
      1x (missing)
           two/sub/pom.xml
  
  3 POMs checked; 2 discrepancies found
  [1]
  $ "$TESTDIR/../pom-team.py" check one
  1 POMs checked; 0 discrepancies found
  $ "$TESTDIR/../pom-team.py" check -m -p ada 2>/dev/null | grep -A3 email
    email:
      1x ada@example.org
      2x (missing)
           one/pom.xml

Generate XML:

  $ "$TESTDIR/../pom-team.py" xml -d -p ada
  \t<developers> (esc)
  \t\t<developer> (esc)
  \t\t\t<id>ada</id> (esc)
  \t\t\t<name>Ada L</name> (esc)
  \t\t\t<url>https://imagej.net/people/ada</url> (esc)
  \t\t</developer> (esc)
  \t</developers> (esc)
  $ "$TESTDIR/../pom-team.py" xml -c -p bob
  \t<contributors> (esc)
  \t\t<contributor> (esc)
  \t\t\t<name>Bob &amp; Co</name> (esc)
  \t\t\t<properties><id>bob</id></properties> (esc)
  \t\t</contributor> (esc)
  \t</contributors> (esc)
