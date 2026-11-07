#!/bin/sh

# github-actionify.sh
#
# Script for enabling or updating GitHub Action builds for a given repository.

#set -e

ciDir=.github
ciSlugBuild=workflows/build.yml
ciConfigBuild=$ciDir/$ciSlugBuild
ciSetupScript=$ciDir/setup.sh
ciBuildScript=$ciDir/build.sh
ciObsoleteConfigs="$ciDir/workflows/build-main.yml $ciDir/workflows/build-pr.yml"
pomMinVersion='17.1.1'
tmpFile=github-actionify.tmp
msgPrefix="CI: "
consolidatedMsg="Update CI to current practices"

info() { echo "- $*"; }
warn() { echo "[WARNING] $*" 1>&2; }
err() { echo "[ERROR] $*" 1>&2; }
die() { err "$@"; exit 1; }

check() {
	for tool in "$@"
	do
		which "$tool" >/dev/null ||
			die "The '$tool' utility is required but not found"
	done
}

# Commits staged changes, unless commits are being consolidated into one.
commit() {
	test "$consolidate" && return
	$EXEC git diff-index --quiet --cached HEAD -- ||
		$EXEC git commit -q -m "$msgPrefix$1"
}

# Returns success iff version $1 is strictly less than version $2.
versionLessThan() {
	awk -v a="$1" -v b="$2" 'BEGIN {
		na = split(a, x, "."); nb = split(b, y, ".")
		n = na > nb ? na : nb
		for (i = 1; i <= n; i++) {
			if (x[i] + 0 < y[i] + 0) exit 0
			if (x[i] + 0 > y[i] + 0) exit 1
		}
		exit 1
	}'
}

# Line patterns (POSIX EREs) of every workflow file this script has ever
# generated, across all its historical versions. Any line of a workflow file
# not matching one of these patterns indicates a manual customization.
workflowPatterns() {
	cat <<'EOL'
^[[:space:]]*$
^name: (build|build PR|SciJava CI|SciJava PR CI)$
^on:$
^  (push|pull_request):$
^    (branches|tags):$
^      - [A-Za-z0-9._/-]+$
^      - "\*-\[0-9\]\+\.\*"$
^jobs:$
^  build:$
^    runs-on: ubuntu-latest$
^    steps:$
^      - uses: actions/checkout@v[0-9]+$
^      - name: (Set up JDK 8|Set up Java|Cache m2 modules|Cache m2 folder|Set up CI environment|Execute the build|Build with Maven|Set up conda|Install conda packages)$
^        uses: (actions/setup-java|actions/cache|s-weigand/setup-conda)@v[0-9]+$
^        (with|env):$
^        shell: bash$
^        run: (\./)?\.github/(setup|build)\.sh$
^        run: conda env update -f environment\.yml -n base$
^          java-version: '?[0-9.]+'?$
^          distribution: '[a-z]+'$
^          cache: 'maven'$
^          path: ~/\.m2(/repository)?$
^          cache-name: cache-(m2|node-modules)$
^          key: \$\{\{ runner\.os \}\}-build-\$\{\{ env\.cache-name \}\}.*$
^          restore-keys: \|$
^            \$\{\{ runner\.os \}\}-.*$
^          FROM_PR: true$
^          [A-Z_]+: \$\{\{ secrets\.[A-Z_]+ \}\}$
EOL
}

# Line patterns of every CI setup/build script this script has ever generated.
scriptPatterns() {
	cat <<'EOL'
^[[:space:]]*$
^#!/bin/(ba)?sh$
^curl -fsLO https://raw\.githubusercontent\.com/scijava/scijava-scripts/(master|main)/[a-z-]+\.sh$
^sh [a-z-]+\.sh$
EOL
}

# Warns if the given file contains lines not matching the given patterns.
# Records the fact, so that the script exits with code 2 when finished.
checkCustomized() {
	file=$1
	patterns=$2
	test -f "$file" || return
	custom=$($patterns | grep -vE -f /dev/stdin "$file")
	test "$custom" || return
	warn "$file contains customizations, which will be lost:"
	echo "$custom" | sed 's/^/    | /' 1>&2
	customized=true
}

# Determines the major Java version given by the property named $1,
# or prints nothing if it cannot be determined.
javaVersionProperty() {
	prop=$1
	jv=
	if which mvn >/dev/null 2>&1
	then
		# Note: The sed expression strips stray ANSI escape sequences.
		jv=$(mvn -B -q -Denforcer.skip=true \
			org.apache.maven.plugins:maven-help-plugin:3.5.1:evaluate \
			-Dexpression="$prop" -DforceStdout 2>/dev/null |
			sed 's;.\[[0-9;]*m;;g')
	fi
	case "$jv" in
		[0-9]*) ;;
		*) jv=$(grep -o "<$prop>[^<]*" pom.xml | head -n1 | sed 's;.*>;;') ;;
	esac
	# Convert legacy version strings (e.g. 1.8) to modern ones (e.g. 8).
	case "$jv" in
		1.*) jv=${jv#1.} ;;
	esac
	case "$jv" in
		''|*[!0-9]*) ;;
		*) echo "$jv" ;;
	esac
}

# Determines the Java version needed to build the project: the higher of
# the main code's target version and the test code's target version.
javaVersion() {
	jv=$(javaVersionProperty scijava.jvm.version)
	if [ -z "$jv" ]
	then
		warn "Could not determine Java version; defaulting to 8"
		jv=8
	fi
	# Note: The test target version defaults to the main one, but can be
	# set higher, e.g. so that tests can use newer libraries.
	tv=$(javaVersionProperty scijava.jvm.test.version)
	test -n "$tv" && test "$tv" -gt "$jv" && jv=$tv
	echo "$jv"
}

update() {
	file=$1
	msg=$2
	exe=$3
	test "$msg" || msg="update $file"
	if [ -e "$file" ]
	then
		if diff -q "$file" "$tmpFile" >/dev/null
		then
			info "$file is already up to date"
		else
			info "Updating $file"
			$EXEC rm -rf "$file"
			$EXEC mv -f "$tmpFile" "$file"
		fi
	else
		info "Creating $file"
		$EXEC mkdir -p "$(dirname "$file")"
		$EXEC mv "$tmpFile" "$file"
	fi
	rm -rf "$tmpFile"
	$EXEC git add "$file"
	if [ -n "$exe" ]
	then
		case "$(git ls-files -s "$file" 2>/dev/null)" in
			100755*) ;;
			*)
				info "Adding execute permission to $file"
				$EXEC git update-index --chmod=+x "$file"
				;;
		esac
	fi
	commit "$msg"
}

process() {
	cd "$1" || die "No such directory: $1"

	# -- Git sanity checks --

	repoSlug=$(grep '<connection>' pom.xml | sed 's;.*github.com[/:]\(.*/.*\)</connection>.*;\1;')
	test "$repoSlug" && info "Repository = $repoSlug" || die 'Could not determine GitHub repository slug'
	case "$repoSlug" in
		*.git)
			die "GitHub repository slug ('$repoSlug') ends in '.git'; please fix the POM"
			;;
	esac
	git fetch >/dev/null
	git diff-index --quiet HEAD -- || die "Dirty working copy"
	currentBranch=$(git rev-parse --abbrev-ref HEAD)
	upstreamBranch=$(git rev-parse --abbrev-ref --symbolic-full-name @{u})
	remote=${upstreamBranch%/*}
	defaultBranch=$(git remote show "$remote" | grep "HEAD" | sed 's/.*: //')
	test "$currentBranch" = "$defaultBranch" || die "Non-default branch: $currentBranch"
	git merge --ff --ff-only 'HEAD@{u}' >/dev/null ||
		die "Cannot fast forward (local diverging?)"
#	test "$(git rev-parse HEAD)" = "$(git rev-parse 'HEAD@{u}')" ||
#		die "Mismatch with upstream branch (local ahead?)"

	# -- POM sanity checks --

	parent=$(grep -A4 '<parent>' pom.xml | grep '<artifactId>' | sed 's;.*<artifactId>\(.*\)</artifactId>.*;\1;')
	if [ -z "$SKIP_PARENT_CHECK" ]
	then
		test "$parent" = "pom-scijava" ||
			die "Not pom-scijava parent: $parent. Run with -p flag to skip this check."
	fi

	# -- GitHub Action sanity checks --

	test -e "$ciDir" -a ! -d "$ciDir" && die "$ciDir is not a directory"
	test -e "$ciConfigBuild" -a ! -f "$ciConfigBuild" && die "$ciConfigBuild is not a regular file"

	customized=

	# If any CI was already in place, consolidate all changes into one commit.
	consolidate=
	for f in .travis.yml .travis "$ciSetupScript" "$ciBuildScript" "$ciDir"/workflows/*
	do
		test -e "$f" && consolidate=true
	done
	test "$consolidate" &&
		info "Existing CI configuration detected; changes will be made as a single commit"

	checkCustomized "$ciConfigBuild" workflowPatterns
	checkCustomized "$ciSetupScript" scriptPatterns
	checkCustomized "$ciBuildScript" scriptPatterns

	# -- Do things --

	# Change pom.xml from Travis CI to GitHub Actions
	domain="github.com"
	sed 's/Travis CI/GitHub Actions/g' pom.xml |
		sed "s;travis-ci.*;github.com/$repoSlug/actions</url>;g" >"$tmpFile"
	update pom.xml "switch from Travis CI to GitHub Actions"

	# -- GitHub Action steps --

	javaVersion=$(javaVersion)
	info "Java version = $javaVersion"

	actionCheckout="uses: actions/checkout@v6"
	actionSetupJava="name: Set up Java
        uses: actions/setup-java@v5
        with:
          java-version: '$javaVersion'
          distribution: 'zulu'
          cache: 'maven'"
	actionSetupConda="name: Set up conda
        uses: s-weigand/setup-conda@v1
      - name: Install conda packages
        run: conda env update -f environment.yml -n base"
	actionSetupCI="name: Set up CI environment
        run: $ciSetupScript
        shell: bash"
	actionExecuteBuild="name: Execute the build
        run: $ciBuildScript
        shell: bash"
	actionSecrets="env:
          GPG_KEY_NAME: \${{ secrets.GPG_KEY_NAME }}
          GPG_PASSPHRASE: \${{ secrets.GPG_PASSPHRASE }}
          MAVEN_USER: \${{ secrets.MAVEN_USER }}
          MAVEN_PASS: \${{ secrets.MAVEN_PASS }}
          CENTRAL_USER: \${{ secrets.CENTRAL_USER }}
          CENTRAL_PASS: \${{ secrets.CENTRAL_PASS }}
          SIGNING_ASC: \${{ secrets.SIGNING_ASC }}"

	# Add/update the GitHub Actions build configuration file.
	cat >"$tmpFile" <<EOL
name: build

on:
  push:
    branches:
      - $defaultBranch
    tags:
      - "*-[0-9]+.*"
  pull_request:
    branches:
      - $defaultBranch

jobs:
  build:
    runs-on: ubuntu-latest

    steps:
      - $actionCheckout
      - $actionSetupJava
EOL
	test -f environment.yml && echo "      - $actionSetupConda" >>"$tmpFile"
	cat >>"$tmpFile" <<EOL
      - $actionSetupCI
      - $actionExecuteBuild
        $actionSecrets
EOL
	update "$ciConfigBuild" "add/update build action"

	# Remove obsolete GitHub Actions build configuration files.
	for f in $ciObsoleteConfigs
	do
		test -e "$f" || continue
		checkCustomized "$f" workflowPatterns
		info "Removing obsolete $f"
		$EXEC git rm -q -r "$f"
		commit "remove obsolete $f"
	done

	# Add/update the GitHub Actions setup script.
	cat >"$tmpFile" <<EOL
#!/bin/sh
curl -fsLO https://raw.githubusercontent.com/scijava/scijava-scripts/main/ci-setup-github-actions.sh
sh ci-setup-github-actions.sh
EOL
	chmod +x "$tmpFile"
	update "$ciSetupScript" "add executable script $ciSetupScript" "true"

	# Add/update the GitHub Actions build script.
	cat >"$tmpFile" <<EOL
#!/bin/sh
curl -fsLO https://raw.githubusercontent.com/scijava/scijava-scripts/main/ci-build.sh
sh ci-build.sh
EOL
	chmod +x "$tmpFile"
	update "$ciBuildScript" "add executable script $ciBuildScript" "true"

	# Upgrade version of pom-scijava.
	if [ -z "$SKIP_PARENT_CHECK" ]
	then
		version=$(grep -A4 '<parent>' pom.xml | grep '<version>' | sed 's;.*<version>\(.*\)</version>.*;\1;')
		if versionLessThan "$version" "$pomMinVersion"
		then
			info 'Upgrading pom-scijava version'
			sed "s|^		<version>$version</version>$|		<version>$pomMinVersion</version>|" pom.xml >"$tmpFile"
			update pom.xml "update pom-scijava parent to $pomMinVersion"
		else
			info "Version of pom-scijava ($version) is OK"
		fi
	fi

	# ensure <releaseProfiles> section is present
	releaseProfile=$(grep '<releaseProfiles>' pom.xml 2>/dev/null | sed 's/[^>]*>//' | sed 's/<.*//')
	if [ "$releaseProfile" ]
	then
		case "$releaseProfile" in
			sign,deploy-to-scijava)
				info 'No changes needed to <releaseProfiles> property'
				;;
			deploy-to-scijava)
				info 'Updating <releaseProfiles> property'
				sed 's;\(<releaseProfiles>\).*\(</releaseProfiles>\);\1sign,deploy-to-scijava\2;' pom.xml >"$tmpFile"
				update pom.xml 'sign JARs when deploying releases'
				;;
			*)
				warn "Unknown release profile: $releaseProfile"
				;;
		esac
	else
		info 'Adding <releaseProfiles> property'
		cp pom.xml "$tmpFile"
		perl -0777 -i -pe 's/(\n\t<\/properties>\n)/\n\n\t\t<!-- NB: Deploy releases to the SciJava Maven repository. -->\n\t\t<releaseProfiles>sign,deploy-to-scijava<\/releaseProfiles>\1/igs' "$tmpFile"
		update pom.xml 'deploy releases to the SciJava repository'
	fi

	# Add/update the README badge.
	# https://docs.github.com/en/actions/managing-workflow-runs/adding-a-workflow-status-badge
	# Any existing Travis CI or GitHub Actions badge for this repository is
	# replaced with the current one, and any further such badges are removed.
	badge="[![Build Status](https://$domain/$repoSlug/actions/$ciSlugBuild/badge.svg)](https://$domain/$repoSlug/actions/$ciSlugBuild)"
	if [ ! -f README.md ]
	then
		info "No README.md; skipping GitHub Action badge"
	elif SLUG=$(echo "$repoSlug" | sed 's/\./\\./g') awk -v badge="$badge" '
		BEGIN {
			gha = "\\[!\\[[^]]*\\]\\(https://github\\.com/" ENVIRON["SLUG"] "/(actions/)?workflows/[^)]*/badge\\.svg[^)]*\\)\\]\\([^)]*\\)"
			travis = "\\[!\\[[^]]*\\]\\(https?://(api\\.)?travis-ci\\.(org|com)/[^)]*\\)\\]\\([^)]*\\)"
			pat = "(" gha ")|(" travis ")"
		}
		{
			line = $0; out = ""
			while (match(line, pat)) {
				out = out substr(line, 1, RSTART - 1)
				if (!found) { out = out badge; found = 1 }
				line = substr(line, RSTART + RLENGTH)
			}
			out = out line
			# Drop lines emptied by badge removal, plus one following blank line.
			if (out != $0 && out ~ /^[ \t]*$/) { dropBlank = 1; next }
			if (dropBlank && out ~ /^[ \t]*$/) { dropBlank = 0; next }
			dropBlank = 0
			print out
		}
		END { exit found ? 0 : 3 }
	' README.md >"$tmpFile"
	then
		update README.md 'update README.md badge link'
	else
		info "Adding GitHub Action badge to README.md"
		echo "$badge" >"$tmpFile"
		echo >>"$tmpFile"
		cat README.md >>"$tmpFile"
		update README.md 'add README.md badge link'
	fi

	# remove old Travis CI configuration
	if [ -e .travis.yml -o -e .travis ]
	then
		info "Removing Travis CI configuration"
		test ! -e .travis.yml || $EXEC git rm -q -rf .travis.yml
		test ! -e .travis || $EXEC git rm -q -rf .travis
		commit "remove Travis CI configuration"
	else
		info "No old Travis CI configuration to remove"
	fi

	# Commit all changes at once, if consolidating.
	if [ "$consolidate" ]
	then
		if [ "$EXEC" ]
		then
			info "Any changes would be committed as: $consolidatedMsg"
		elif git diff-index --quiet --cached HEAD --
		then
			info "No changes needed"
		else
			git commit -q -m "$consolidatedMsg"
			info "Committed: $consolidatedMsg"
		fi
	fi

	if [ "$customized" ]
	then
		err "Customizations were overwritten; please review the changes"
		exit 2
	fi
}

cat <<EOL
---------------------------------------------------------------------
This script sets up continuous integration (CI) using GitHub Actions.
It will add CI configuration if none is present, or update it to the
latest best practices otherwise. Note that for your project to deploy
build artifacts to maven.scijava.org or oss.sonatype.org, deployment
credentials must be available during the CI build; contact a SciJava
administrator via https://forum.image.sc/ to request them be added as
secrets to your GitHub organization if they aren't already present.
---------------------------------------------------------------------
EOL

# call check method to verify prerequisites
check git grep sed perl awk

# parse arguments
EXEC=:
SKIP_PARENT_CHECK=
while test $# -gt 0
do
	case "$1" in
	-f) EXEC=;;
	-p) SKIP_PARENT_CHECK=true;;
	--) break;;
	-*) echo "Ignoring unknown option: $1" >&2; break;;
	*) break;;
	esac
	shift
done

test "$EXEC" && warn "Simulation only. Run with -f flag to go for real."

# process arguments
# Exit code: 0 = success; 1 = error; 2 = customizations were overwritten.
# With multiple directories, the most severe outcome determines the exit code.
if [ $# -gt 0 ]
then
	status=0
	for d in "$@"
	do
		(
			echo "[$d]"
			process "$d"
		)
		rc=$?
		case "$rc" in
			0) ;;
			2) test "$status" -eq 0 && status=2 ;;
			*) status=1 ;;
		esac
	done
	exit "$status"
else
	process .
fi
