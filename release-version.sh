#!/bin/sh

# ============================================================================
# release-version.sh
# ============================================================================
# Releases a new version of a component extending the pom-scijava parent,
# or releases several modules of a multi-module repository in succession.
#
# Authors: Johannes Schindelin & Curtis Rueden
# ============================================================================

# -- Avoid localized output that might confuse the script --

export LC_ALL=C

# -- Constants --

CENTRAL=https://repo1.maven.org/maven2
CI_APPEAR_TIMEOUT=600
CENTRAL_POLL_INTERVAL=120
CENTRAL_TIMEOUT=7200
SCIJAVA_BASE_REPOSITORY=-DaltDeploymentRepository=scijava.releases::default::dav:https://maven.scijava.org/content/repositories
SCIJAVA_RELEASES_REPOSITORY=$SCIJAVA_BASE_REPOSITORY/releases
SCIJAVA_THIRDPARTY_REPOSITORY=$SCIJAVA_BASE_REPOSITORY/thirdparty

case "$0" in
	*/*) SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd) ;;
	*) SCRIPT_DIR=$(cd "$(dirname "$(command -v "$0")")" && pwd) ;;
esac
VALID_SEMVER_BUMP="$SCRIPT_DIR/valid-semver-bump.sh"

# -- Functions --

debug() {
	test "$DEBUG" || return 0
	echo "[DEBUG] $*"
}

log() {
	echo "[release-version] $(date '+%H:%M:%S') $*"
}

die() {
	echo "$*" >&2
	test "$released" &&
		echo "Note: Bump commits for $released are not yet pushed.
Repeat the same command to resume, or push them with: git push ${REMOTE:-$remote} HEAD" >&2
	exit 1
}

no_changes_pending() {
	git update-index -q --refresh &&
	git diff-files --quiet --ignore-submodules &&
	git diff-index --cached --quiet --ignore-submodules HEAD --
}

# Verifies that the configured push remote has a writable push URL.
check_push_rights() {
	debug "Checking repository push rights"
	push=$(git remote -v | grep "^$REMOTE	" | grep '(push)')
	test "$push" || die "No push URL found for remote $REMOTE.
Please use \"git remote -v\" to double check your remote settings."
	echo "$push" | grep -q 'git:/' && die "Remote $REMOTE is read-only.
Please use \"git remote set-url $REMOTE ...\" to change it."
}

# -- Multi-module helper functions --

# Prints the module directories listed in the given aggregator POM.
pom_modules() {
	sed -n 's;.*<module>\([^<]*\)</module>.*;\1;p' "$1"
}

# Prints the artifactId of the given POM, ignoring that of its parent.
pom_artifactId() {
	awk '
		/<parent>/ { inParent = 1 }
		/<\/parent>/ { inParent = 0; next }
		!inParent && /<artifactId>/ {
			sub(/.*<artifactId>/, ""); sub(/<\/artifactId>.*/, ""); print; exit
		}
	' "$1"
}

# Prints the names of properties used as the version of the given artifactId
# in the given POM. E.g., <version>${scijava-meta.version}</version>.
# Also prints the <artifactId>.version property when the POM defines it, even
# without a direct dependency, since it may override the version of a
# transitive dependency managed by pom-scijava.
# Note: This assumes the artifactId element precedes the version element.
pom_versionProperties() {
	awk -v artifactId="$2" '
		/<artifactId>/ {
			a = $0; sub(/.*<artifactId>/, "", a); sub(/<\/artifactId>.*/, "", a)
		}
		a == artifactId && /<version>\$\{[^}]*\}<\/version>/ {
			p = $0; sub(/.*<version>\$\{/, "", p); sub(/\}<\/version>.*/, "", p); print p
		}
		index($0, "<" artifactId ".version>") {
			print artifactId ".version"
		}
	' "$1" | sort -u
}

# Prints the value of the given property in the given POM.
pom_property() {
	sed -n "s;.*<$2>\([^<]*\)</$2>.*;\1;p" "$1" | head -n1
}

# Sets the value of the given property in the given POM.
set_pom_property() {
	sed -i.bak "s;<$2>[^<]*</$2>;<$2>$3</$2>;" "$1" &&
	rm -f "$1.bak"
}

# Prints the latest released version of the given artifactId, followed by
# the tag from which it was released, by scanning the release.properties
# files of all tags. This works both for components released individually
# and for those released together as part of an aggregator.
latest_release() {
	git grep -F -e "\\:$1=" $(git tag -l) -- ':/*release.properties' 2>/dev/null |
		sed -n 's;^\([^:]*\):[^:]*:project\.rel\.[^=]*=\(.*\);\2 \1;p' |
		sort -V | tail -n1
}

# Prints the given POM expression for the project in the current directory.
pom_eval() {
	mvn -B -q -N help:evaluate -Dexpression="$1" -DforceStdout 2>/dev/null
}

# -- CI and Maven Central helpers --

# Waits for the CI run of the given tag to complete successfully, rerunning
# its failed jobs after a delay if they failed due to Maven Central throttling.
wait_for_ci() {
	log "Waiting for CI run on $1"
	run=
	elapsed=0
	while test -z "$run"
	do
		run=$(gh run list --branch "$1" --event push --limit 1 \
			--json databaseId -q '.[0].databaseId' 2>/dev/null)
		test "$run" && break
		test "$elapsed" -lt "$CI_APPEAR_TIMEOUT" || die "No CI run found for $1"
		sleep 10
		elapsed=$((elapsed + 10))
	done
	retries=0
	while :
	do
		log "Watching CI run $run"
		gh run watch "$run" --exit-status --interval 60 >/dev/null && break
		gh run view "$run" --log-failed 2>/dev/null | grep -q 'status code: 429' ||
			die "CI run $run failed for $1 (see: gh run view $run --log-failed)"
		test "$retries" -lt "$MAX_RETRIES" ||
			die "CI run $run for $1 was throttled by Maven Central $((retries + 1)) times"
		retries=$((retries + 1))
		log "CI run $run was throttled by Maven Central; rerunning in $RETRY_DELAY seconds"
		sleep "$RETRY_DELAY"
		gh run rerun "$run" --failed || die "Could not rerun CI run $run"
		# Note: Give the rerun time to register, so that we do not watch
		# the previous attempt, which has already completed.
		sleep 30
	done
	log "CI succeeded for $1"
}

# Waits for the given G:A:V to appear on Maven Central.
wait_for_central() {
	url="$CENTRAL/$(echo "$1" | tr . /)/$2/$3/$2-$3.pom"
	log "Waiting for $1:$2:$3 on Maven Central"
	elapsed=0
	until curl -fsI "$url" >/dev/null
	do
		test "$elapsed" -lt "$CENTRAL_TIMEOUT" ||
			die "$1:$2:$3 did not appear on Maven Central after $CENTRAL_TIMEOUT seconds"
		sleep "$CENTRAL_POLL_INTERVAL"
		elapsed=$((elapsed + CENTRAL_POLL_INTERVAL))
	done
	log "$1:$2:$3 is on Maven Central"
}

# -- Single-project release function --

# Releases the project in the current working directory.
# Usage: release_component [<version>] [<skip-push>]
release_component() {
	VERSION=$1
	skipPush=$2

	# -- Extract project details --
	debug "Extracting project details"

	echoArg='${project.version}:${license.licenseName}:${project.parent.groupId}:${project.parent.artifactId}:${project.parent.version}:${license.skipUpdateProjectLicense}'
	projectDetails=$(mvn -B -N -Dexec.executable=echo -Dexec.args="$echoArg" exec:exec -q)
	test $? -eq 0 || projectDetails=$(mvn -B -U -N -Dexec.executable=echo -Dexec.args="$echoArg" exec:exec -q)
	test $? -eq 0 || die "Could not extract version from pom.xml. Error follows:\n$projectDetails"
	printf '%s' "$projectDetails\n" | grep -Fqv '[ERROR]' ||
		die "Error extracting version from pom.xml. Error follows:\n$projectDetails"
	# HACK: Even with -B, some versions of mvn taint the output with the <ESC>[0m
	# color reset sequence. So we forcibly remove such sequences, just to be safe.
	projectDetails=$(printf '%s' "$projectDetails" | sed -r "s/\x1B\[([0-9]{1,2}(;[0-9]{1,2})?)?[mGK]//g")
	# And also remove extraneous newlines, particularly any trailing ones.
	projectDetails=$(printf '%s' "$projectDetails" | tr -d '\n')
	currentVersion=${projectDetails%%:*}
	projectDetails=${projectDetails#*:}
	licenseName=${projectDetails%%:*}
	projectDetails=${projectDetails#*:}
	parentGroup=${projectDetails%%:*}
	projectDetails=${projectDetails#*:}
	parentArtifact=${projectDetails%%:*}
	projectDetails=${projectDetails#*:}
	parentVersion=${projectDetails%%:*}
	parentGAV="${parentGroup}:${parentArtifact}:${parentVersion}"
	skipUpdateProjectLicense=${projectDetails#*:}

	# -- Sanity checks --
	debug "Performing sanity checks"

	# Discern default branch and remote.
	debug "Discerning default branch"
	currentBranch=$(git rev-parse --abbrev-ref --symbolic-full-name HEAD)
	upstreamBranch=$(git rev-parse --abbrev-ref --symbolic-full-name '@{u}') ||
		die "The current branch has no upstream branch."
	remote=${upstreamBranch%/*}
	# If REMOTE is unset, use branch's upstream remote by default.
	REMOTE="${REMOTE:-$remote}"
	defaultBranch=$(git remote show "$REMOTE" | grep "HEAD branch" | sed 's/.*: //')

	# Check that we have push rights to the repository.
	if test -z "$skipPush"
	then
		check_push_rights
	fi

	# Discern the version to release.
	debug "Gleaning release version"
	pomVersion=${currentVersion%-SNAPSHOT}
	test "$VERSION" -o ! -t 0 || {
		printf 'Version? [%s]: ' "$pomVersion"
		read -r VERSION
		test "$VERSION" || VERSION=$pomVersion
	}

	# Check that the release version number starts with a digit.
	test "$VERSION" || die 'Please specify the version to release!'
	test "$SKIP_VERSION_CHECK" || {
		case "$VERSION" in
		[0-9]*)
			;;
		*)
			die "Version '$VERSION' does not start with a digit!
If you are sure, try again with --skip-version-check flag."
		esac
	}

	# Check that the release version number conforms to SemVer.
	test -f "$VALID_SEMVER_BUMP" ||
		die "Missing helper script at '$VALID_SEMVER_BUMP'
Do you have a full clone of https://github.com/scijava/scijava-scripts?"
	test "$SKIP_VERSION_CHECK" || {
		debug "Checking conformance to SemVer"
		sh -$- "$VALID_SEMVER_BUMP" "$pomVersion" "$VERSION" ||
			die "If you are sure, try again with --skip-version-check flag."
	}

	# Check that the project extends the latest version of pom-scijava.
	test "$SKIP_VERSION_CHECK" -o "$parentGroup" != "org.scijava" -o "$parentArtifact" != "pom-scijava" || {
		debug "Checking pom-scijava parent version"
		psjMavenMetadata=$CENTRAL/org/scijava/pom-scijava/maven-metadata.xml
		latestParentVersion=$(curl -fsL "$psjMavenMetadata" | grep '<release>' | sed 's;.*>\([^<]*\)<.*;\1;')
		currentParentVersion=${parentGAV##*:}
		test "$currentParentVersion" = "$latestParentVersion" ||
			die "Newer version of parent '$parentGAV' is available: $latestParentVersion.
I recommend you update it before releasing.
Or if you know better, try again with --skip-version-check flag."
	}

	# Check that the working copy is clean.
	debug "Checking if working copy is clean"
	no_changes_pending || die 'There are uncommitted changes!'
	test -z "$(git ls-files -o --exclude-standard)" ||
		die 'There are untracked files! Please stash them before releasing.'

	# Check that we are on the main branch.
	test "$SKIP_BRANCH_CHECK" || {
		debug "Checking current branch"
		test "$currentBranch" = "$defaultBranch" || die "Non-default branch: $currentBranch.
If you are certain you want to release from this branch,
try again with --skip-branch-check flag."
	}

	# Detect whether we are releasing a module of a multi-module repository.
	# If so, the module is released on its own, from its own directory.
	debug "Checking for multi-module repository"
	moduleDir=
	if test "$(git rev-parse --show-prefix)" -a -f ../pom.xml
	then
		pom_modules ../pom.xml | grep -qxF "$(basename "$PWD")" &&
			moduleDir=$(basename "$PWD")
	fi
	if test "$moduleDir"
	then
		debug "Releasing module '$moduleDir' of multi-module repository"
		artifactId=$(pom_artifactId pom.xml)
		test "$artifactId" || die "Could not extract artifactId from pom.xml"
		siblingDirs=$(pom_modules ../pom.xml | grep -vxF "$moduleDir")

		# Plan which SNAPSHOT versions of sibling modules to pin to releases.
		# Each line of siblingPins is: <property> <snapshot-version> <release-version>
		debug "Checking versions of sibling module dependencies"
		siblingPins=
		for siblingDir in $siblingDirs
		do
			test -f "../$siblingDir/pom.xml" || continue
			siblingArtifactId=$(pom_artifactId "../$siblingDir/pom.xml")
			for property in $(pom_versionProperties pom.xml "$siblingArtifactId")
			do
				snapshotVersion=$(pom_property pom.xml "$property")
				case "$snapshotVersion" in
					*-SNAPSHOT) ;;
					*) continue ;;
				esac
				release=$(latest_release "$siblingArtifactId")
				test "$release" || die "No release of sibling module '$siblingArtifactId' found.
Please release it first, then try again."
				releaseVersion=${release%% *}
				releaseTag=${release#* }
				debug "Pinning $property: $snapshotVersion -> $releaseVersion"
				# Note: Changes to versions, SCM tags and copyright years do not count.
				test "$SKIP_VERSION_CHECK" ||
				git diff --quiet \
					-I'<version>[^<]*</version>' \
					-I'\.version>[^<]*</' \
					-I'<tag>[^<]*</tag>' \
					-I'Copyright (C)' \
					"$releaseTag" HEAD -- "../$siblingDir" \
					":(exclude)../$siblingDir/release.properties" ||
					die "Sibling module '$siblingArtifactId' has changed since its $releaseVersion release.
Please release it first, so that $artifactId can depend on those changes.
Use \"git diff $releaseTag HEAD -- ../$siblingDir\" to see what changed.
Or if you are sure, try again with --skip-version-check flag."
				siblingPins="$siblingPins$property $snapshotVersion $releaseVersion
"
			done
		done
	fi

	# Check that the main branch isn't behind the upstream branch.
	debug "Ensuring local branch is up-to-date"
	HEAD="$(git rev-parse HEAD)" &&
	git fetch "$REMOTE" "$defaultBranch" &&
	FETCH_HEAD="$(git rev-parse FETCH_HEAD)" &&
	test "$FETCH_HEAD" = HEAD ||
	test "$FETCH_HEAD" = "$(git merge-base "$FETCH_HEAD" "$HEAD")" ||
		die "'$defaultBranch' is not up-to-date"

	# Check for release-only files committed to the main branch.
	debug "Checking for spurious release-only files"
	for release_file in release.properties pom.xml.releaseBackup
	do
		if [ -e "$release_file" ]
		then
			echo "=========================================================================="
			echo "NOTE: $release_file was committed to source control. Removing now."
			echo "=========================================================================="
			git rm -rf "$release_file" &&
			git commit "$release_file" \
				-m "Remove $release_file" \
				-m 'It should only exist on release tags.'
		fi
	done

	# Ensure that schema location URL uses HTTPS, not HTTP.
	debug "Checking that schema location URL uses HTTPS"
	if grep -q http://maven.apache.org/xsd/maven-4.0.0.xsd pom.xml >/dev/null 2>/dev/null
	then
		echo "====================================================================="
		echo "NOTE: Your POM's schema location uses HTTP, not HTTPS. Fixing it now."
		echo "====================================================================="
		sed 's;http://maven.apache.org/xsd/maven-4.0.0.xsd;https://maven.apache.org/xsd/maven-4.0.0.xsd;' pom.xml > pom.new &&
		mv -f pom.new pom.xml &&
		git commit pom.xml -m 'POM: use HTTPS for schema location URL' \
			-m 'Maven no longer supports plain HTTP for the schema location.' \
			-m 'And using HTTP now generates errors in Eclipse (and probably other IDEs).'
	fi

	# Check project xmlns, xmlns:xsi, and xsi:schemaLocation attributes.
	debug "Checking correctness of POM project XML attributes"
	grep -qF 'xmlns="http://maven.apache.org/POM/4.0.0"' pom.xml >/dev/null 2>/dev/null &&
		grep -qF 'xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance"' pom.xml >/dev/null 2>/dev/null &&
		grep -qF 'xsi:schemaLocation="http://maven.apache.org/POM/4.0.0 ' pom.xml >/dev/null 2>/dev/null ||
	{
		echo "====================================================================="
		echo "NOTE: Your POM's project attributes are incorrect. Fixing it now."
		echo "====================================================================="
		sed 's;xmlns="[^"]*";xmlns="http://maven.apache.org/POM/4.0.0";' pom.xml > pom.new &&
		mv -f pom.new pom.xml &&
		sed 's;xmlns:xsi="[^"]*";xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance";' pom.xml > pom.new &&
		mv -f pom.new pom.xml &&
		sed 's;xsi:schemaLocation="[^"]*";xsi:schemaLocation="http://maven.apache.org/POM/4.0.0 https://maven.apache.org/xsd/maven-4.0.0.xsd";' pom.xml > pom.new &&
		mv -f pom.new pom.xml &&
		git commit pom.xml -m 'POM: fix project attributes' \
			-m 'The XML schema for Maven POMs is located at:' \
			-m '  https://maven.apache.org/xsd/maven-4.0.0.xsd' \
			-m 'Its XML namespace is the string:' \
			-m '  http://maven.apache.org/POM/4.0.0' \
			-m 'So that exact string must be the value of xmlns. It must also
match the first half of xsi:schemaLocation, which maps that
namespace to an actual URL online where the schema resides.
Otherwise, the document is not a Maven POM.' \
			-m 'Similarly, the xmlns:xsi attribute of an XML document declaring a
particular schema should always use the string identifier:' \
			-m '  http://www.w3.org/2001/XMLSchema-instance' \
			-m "because that's the namespace identifier for instances of an XML schema." \
			-m "For details, see the specification at: https://www.w3.org/TR/xmlschema-1/"
	}

	# Change forum references from forum.image.net to forum.image.sc.
	debug "Checking correctness of forum URL references"
	if grep -q 'https*://forum.imagej.net' pom.xml >/dev/null 2>/dev/null
	then
		echo "================================================================"
		echo "NOTE: Your POM still references forum.imagej.net. Fixing it now."
		echo "================================================================"
		sed 's;https*://forum.imagej.net;https://forum.image.sc;g' pom.xml > pom.new &&
		mv -f pom.new pom.xml &&
		git commit pom.xml \
			-m 'POM: fix forum.image.sc tag link' \
			-m 'The Discourse software updated the tags path from /tags/ to /tag/.'
	fi

	# Ensure that references to forum.image.sc use /tag/, not /tags/.
	debug "Checking correctness of forum tag references"
	if grep -q forum.image.sc/tags/ pom.xml >/dev/null 2>/dev/null
	then
		echo "=================================================================="
		echo "NOTE: Your POM has an old-style forum.image.sc tag. Fixing it now."
		echo "=================================================================="
		sed 's;forum.image.sc/tags/;forum.image.sc/tag/;g' pom.xml > pom.new &&
		mv -f pom.new pom.xml &&
		git commit pom.xml \
			-m 'POM: fix forum.image.sc tag link' \
			-m 'The Discourse software updated the tags path from /tags/ to /tag/.'
	fi

	# Ensure license headers are up-to-date.
	test "$SKIP_LICENSE_UPDATE" -o -z "$licenseName" -o "$licenseName" = "N/A" -o "$skipUpdateProjectLicense" = "true" || {
		debug "Ensuring that license headers are up-to-date"
		mvn license:update-project-license license:update-file-header &&
		git add LICENSE.txt || die 'Failed to update copyright blurbs.
You can skip the license update using the --skip-license-update flag.'
		no_changes_pending ||
			die 'Copyright blurbs needed an update -- commit changes and try again.
Or if the license headers are being added erroneously to certain files,
exclude them by setting license.excludes in your POM; e.g.:

   <license.excludes>**/script_templates/**</license.excludes>

Alternately, try again with the --skip-license-update flag.'
	}

	# Pin SNAPSHOT dependencies on sibling modules to their release versions.
	# The release plugin refuses to release with SNAPSHOT dependencies. This pin
	# commit is later squashed into the release commit, and is not on the branch.
	preReleaseHead=$(git rev-parse HEAD)
	if test "$siblingPins"
	then
		debug "Pinning sibling module dependencies to release versions"
		printf '%s' "$siblingPins" | while read -r property snapshotVersion releaseVersion
		do
			$DRY_RUN set_pom_property pom.xml "$property" "$releaseVersion"
		done &&
		$DRY_RUN git commit -m "Use release versions of sibling modules" pom.xml ||
			die 'Failed to pin sibling module dependencies to release versions.'
	fi

	# Prepare new release without pushing (requires the release plugin >= 2.1).
	debug "Preparing new release"
	$DRY_RUN mvn $BATCH_MODE release:prepare -DpushChanges=false -Dresume=false $TAG_ARG \
	        $PROFILE $DEV_VERSION -DreleaseVersion="$VERSION" \
		"-Darguments=-Dgpg.skip=true ${EXTRA_ARGS# }" ||
		die "The release preparation step failed -- look above for errors and fix them.
Use \"mvn javadoc:javadoc | grep error\" to check for javadoc syntax errors.
Use \"mvn release:clean && git reset --hard $preReleaseHead\" to start over."

	# Squash the maven-release-plugin's two commits (and any pin commit) into one.
	if test -z "$DRY_RUN"
	then
		debug "Squashing release commits"
		test "[maven-release-plugin] prepare for next development iteration" = \
			"$(git show -s --format=%s HEAD)" ||
			die "maven-release-plugin's commits are unexpectedly missing!"
	fi
	$DRY_RUN git reset --soft "$preReleaseHead" &&

	# For a module of a multi-module repository: restore its SNAPSHOT dependencies
	# on sibling modules, and update sibling modules depending on it to use its new
	# development version.
	if test "$moduleDir"
	then
		debug "Updating sibling module dependency versions"
		printf '%s' "$siblingPins" | while read -r property snapshotVersion releaseVersion
		do
			$DRY_RUN set_pom_property pom.xml "$property" "$snapshotVersion"
		done &&
		if test -z "$DRY_RUN"
		then
			devVersion=$(sed -n "s;^project\.dev\.[^=]*:$artifactId=;;p" release.properties)
			test "$devVersion" || die "Could not extract development version from release.properties"
		else
			devVersion="<dev-version>"
		fi &&
		for siblingDir in $siblingDirs
		do
			siblingPom="../$siblingDir/pom.xml"
			test -f "$siblingPom" || continue
			for property in $(pom_versionProperties "$siblingPom" "$artifactId")
			do
				case "$(pom_property "$siblingPom" "$property")" in
					*-SNAPSHOT)
						debug "Updating $property in $siblingPom to $devVersion"
						$DRY_RUN set_pom_property "$siblingPom" "$property" "$devVersion"
						;;
				esac
			done
		done &&
		$DRY_RUN git add -u -- ..
	fi &&
	if ! git diff-index --cached --quiet --ignore-submodules HEAD --
	then
		if test "$moduleDir"
		then
			$DRY_RUN git commit -m "Bump $artifactId to next development cycle"
		else
			$DRY_RUN git commit -m "Bump to next development cycle"
		fi
	fi &&

	# Check that release-only files were not erroneously committed.
	if test -z "$DRY_RUN"
	then
		debug "Verifying release-only files were not committed"
		for release_file in release.properties pom.xml.releaseBackup
		do
			if git diff --name-only HEAD~1 HEAD | grep -qF "$release_file"
			then
				die "FATAL: $release_file was committed to the branch!
This likely means your IDE automatically staged these files.
Please configure your IDE to NOT auto-stage files during the release process.
You can undo this failed release with:
  git reset --hard HEAD~1
  git tag -d \$(sed -n 's/^scm.tag=//p' < release.properties)
Then try the release again after disabling IDE auto-staging."
			fi
		done
	fi &&

	# Extract the name of the new tag.
	debug "Extracting new tag name"
	if test -z "$DRY_RUN"
	then
		tag=$(sed -n 's/^scm.tag=//p' < release.properties)
	else
		tag="<tag>"
	fi &&

	# Rewrite the tag to include release.properties, squashing any pin commit
	# into the release commit, so that the tag shows all release changes at once.
	debug "Rewriting tag to include release.properties"
	test -n "$tag" &&
	# HACK: SciJava projects use SSH (git@github.com:...) for developerConnection.
	# The release:perform command wants to use the developerConnection URL when
	# checking out the release tag. But reading from this URL requires credentials
	# which the CI system typically does not have. So we replace the scm.url in
	# the release.properties file to use the public (https://github.com/...) URL.
	# This is OK, since release:perform does not need write access to the repo.
	$DRY_RUN sed -i.bak -e 's|^scm.url=scm\\:git\\:git@github.com\\:|scm.url=scm\\:git\\:https\\://github.com/|' release.properties &&
	$DRY_RUN rm release.properties.bak &&
	$DRY_RUN git checkout "$tag" &&
	$DRY_RUN git reset --soft "$preReleaseHead" &&
	$DRY_RUN git add -f release.properties &&
	$DRY_RUN git commit -C "$tag" &&
	$DRY_RUN git tag -d "$tag" &&
	$DRY_RUN git tag "$tag" HEAD &&
	$DRY_RUN git checkout '@{-1}' &&

	# Push the current branch and the tag.
	if test -z "$skipPush"
	then
		debug "Pushing changes"
		$DRY_RUN git push "$REMOTE" HEAD "$tag" || die "Could not push changes"
	fi

	# Remove files generated by the release process. They can end up
	# committed to the mainline branch and hosing up later releases.
	debug "Cleaning up"
	$DRY_RUN rm -f release.properties pom.xml.releaseBackup

	debug "Release complete!"
}

# -- Parse command line --

BATCH_MODE=--batch-mode
SKIP_VERSION_CHECK=
SKIP_BRANCH_CHECK=
SKIP_LICENSE_UPDATE=
SKIP_PUSH=
SKIP_GPG=
TAG=
DEV_VERSION=
EXTRA_ARGS=
ALT_REPOSITORY=
PROFILE=-Pdeploy-to-scijava
DRY_RUN=
DELAY=600
RETRY_DELAY=1800
MAX_RETRIES=2
USAGE=
VERSION=
MODULES=
released=
while test $# -gt 0
do
	case "$1" in
	--dry-run) DRY_RUN=echo;;
	--no-batch-mode) BATCH_MODE=;;
	--skip-version-check) SKIP_VERSION_CHECK=t;;
	--skip-branch-check) SKIP_BRANCH_CHECK=t;;
	--skip-license-update) SKIP_LICENSE_UPDATE=t;;
	--skip-push) SKIP_PUSH=t;;
	--tag=*)
		TAG=${1#--*=};;
	--dev-version=*|--development-version=*)
		DEV_VERSION="-DdevelopmentVersion=${1#--*=}";;
	--extra-arg=*|--extra-args=*)
		EXTRA_ARGS="$EXTRA_ARGS ${1#--*=}";;
	--alt-repository=scijava-releases)
		ALT_REPOSITORY=$SCIJAVA_RELEASES_REPOSITORY;;
	--alt-repository=scijava-thirdparty)
		ALT_REPOSITORY=$SCIJAVA_THIRDPARTY_REPOSITORY;;
	--alt-repository=*|--alt-deployment-repository=*)
		ALT_REPOSITORY="${1#--*=}";;
	--skip-gpg)
		SKIP_GPG=t
		EXTRA_ARGS="$EXTRA_ARGS -Dgpg.skip=true";;
	--delay=*)
		DELAY=${1#--*=};;
	--retry-delay=*)
		RETRY_DELAY=${1#--*=};;
	--max-retries=*)
		MAX_RETRIES=${1#--*=};;
	--help)
		USAGE=t
		break;;
	-*)
		echo "Unknown option: $1" >&2
		USAGE=t
		break;;
	*=*)
		test -z "$VERSION" || {
			echo "Cannot mix <version> and <module>=<version> arguments: $1" >&2
			USAGE=t
			break
		}
		MODULES="$MODULES $1";;
	*)
		test -z "$MODULES" || {
			echo "No version given for module '$1'" >&2
			USAGE=t
			break
		}
		test -z "$VERSION" || {
			echo "Extraneous argument: $1" >&2
			USAGE=t
			break
		}
		VERSION=$1;;
	esac
	shift
done

test "$USAGE" &&
die "Usage: $0 [options] [<version> | <module>=<version> ...]

Releases a single project (in the current directory), or several modules
of a multi-module repository in succession.

Single release:
  $0 [options] [<version>]

  Where <version> is the version to release. If omitted, it will prompt you.

  To release a single module of a multi-module repository, run this script
  from the module's directory. Its SNAPSHOT dependencies on sibling modules
  are pinned to their latest releases for the release, and afterward,
  sibling modules depending on it are updated to its new development version.

Multi-module sequence:
  $0 [options] <module>=<version> [<module>=<version> ...]

  Where each <module> is a module directory of the multi-module repository
  (relative to the repository root), or . for the root (aggregator) project,
  and <version> is the version to release. Each module is released, its tag
  pushed, and its CI build and Maven Central deployment awaited before moving
  on to the next module. Development bump commits stay local until all
  modules succeed, then the branch is pushed once (unless --skip-push).
  Repeating the same command after a failure resumes rather than releasing
  already released modules again.

Options include:
  --dry-run               - Simulate the release without actually doing it.
  --no-batch-mode         - Allow interactive Maven prompts.
  --skip-version-check    - Skips the SemVer, parent pom and sibling module
                            version checks.
  --skip-branch-check     - Skips the default branch check.
  --skip-license-update   - Skips update of the copyright blurbs.
  --skip-push             - Do not push to the remote git repository (for
                            multi-module sequences, tags are still pushed,
                            and only the branch push at the end is skipped).
  --tag=<tag>             - Specify release tag name explicitly (single
                            module only).
  --dev-version=<x.y.z>   - Specify next development version explicitly;
                            e.g.: if you release 2.0.0-beta-1, by default
                            Maven will set the next development version at
                            2.0.0-beta-2-SNAPSHOT, but maybe you want to
                            set it to 2.0.0-SNAPSHOT instead (single
                            module only).
  --extra-arg=<arg>       - Pass an extra argument to Maven (repeatable).
  --alt-repository=<repo> - Deploy release to a different remote repository.
  --skip-gpg              - Do not perform GPG signing of artifacts.
  --delay=<seconds>       - Wait between modules in a sequence, to spare
                            Maven Central (default: 600).
  --retry-delay=<seconds> - Wait before rerunning CI that was throttled by
                            Maven Central (default: 1800).
  --max-retries=<n>       - Rerun throttled CI at most this many times per
                            module (default: 2).
"

# -- Validate options --

case "$DELAY" in ''|*[!0-9]*) die "Invalid --delay value: '$DELAY'" ;; esac
case "$RETRY_DELAY" in ''|*[!0-9]*) die "Invalid --retry-delay value: '$RETRY_DELAY'" ;; esac
case "$MAX_RETRIES" in ''|*[!0-9]*) die "Invalid --max-retries value: '$MAX_RETRIES'" ;; esac

if test "$TAG"
then
	! git rev-parse --quiet --verify "refs/tags/$TAG" >/dev/null ||
		die "Tag $TAG exists already!"
	TAG_ARG="-Dtag=$TAG"
else
	TAG_ARG=
fi

# -- Execute release --

if test "$MODULES"
then
	# Multi-module sequence mode.
	moduleCount=0
	for spec in $MODULES
	do
		moduleCount=$((moduleCount + 1))
	done
	test "$moduleCount" -le 1 -o -z "$TAG" ||
		die "--tag cannot be used when releasing multiple modules."
	test "$moduleCount" -le 1 -o -z "$DEV_VERSION" ||
		die "--dev-version cannot be used when releasing multiple modules."

	test "$DRY_RUN" || command -v gh >/dev/null || die "The gh command is required."
	rootDir=$(git rev-parse --show-toplevel) || die "Not in a git repository."
	cd "$rootDir" || die "Could not change to $rootDir"
	upstreamBranch=$(git rev-parse --abbrev-ref --symbolic-full-name '@{u}') ||
		die "The current branch has no upstream branch."
	remote=${upstreamBranch%/*}
	REMOTE="${REMOTE:-$remote}"
	check_push_rights

	for spec in $MODULES
	do
		case "$spec" in
			?*=?*) ;;
			*) die "Invalid module specification '$spec' (expected <module>=<version>)" ;;
		esac
		module=${spec%%=*}
		version=${spec#*=}
		test -f "$rootDir/$module/pom.xml" || die "No pom.xml in module '$module'"
		test "$SKIP_VERSION_CHECK" || {
			case "$version" in
				[0-9]*) ;;
				*) die "Version '$version' for module '$module' does not start with a digit!
If you are sure, try again with --skip-version-check flag." ;;
			esac
		}
	done

	first=t
	for spec in $MODULES
	do
		module=${spec%%=*}
		version=${spec#*=}

		cd "$rootDir/$module" || die "Could not change to module '$module'"
		groupId=$(pom_eval project.groupId)
		artifactId=$(pom_eval project.artifactId)
		test "$groupId" -a "$artifactId" || die "Could not read coordinates of module '$module'"
		tag=${TAG:-$artifactId-$version}

		git ls-remote --exit-code --tags "$REMOTE" "refs/tags/$tag" >/dev/null
		lsRemoteStatus=$?
		if test "$lsRemoteStatus" -eq 0
		then
			log "$tag already exists on $REMOTE; skipping its release"
		else
			test "$lsRemoteStatus" -eq 2 || die "Could not query remote tags on $REMOTE"
			test "$first" || {
				log "Waiting $DELAY seconds before the next release"
				$DRY_RUN sleep "$DELAY"
			}
			if git rev-parse -q --verify "refs/tags/$tag" >/dev/null
			then
				log "$tag already exists locally; pushing it"
			else
				log "=== Releasing $artifactId $version ==="
				release_component "$version" t
				test -n "$DRY_RUN" || git rev-parse -q --verify "refs/tags/$tag" >/dev/null ||
					die "Release did not create tag $tag"
				released="${released:+$released }$artifactId"
			fi
			$DRY_RUN git push "$REMOTE" "refs/tags/$tag" || die "Could not push tag $tag"

			# Note: Later modules depending on this one need its new SNAPSHOT
			# version to be resolvable, since release_component reads their
			# project details before pinning their sibling dependencies to
			# releases. And the enforcer rejects SNAPSHOT dependencies, which
			# do not matter for this local install. If the install fails, a
			# later module needing it fails in release_component before its
			# release begins, so we only warn here.
			log "Installing next SNAPSHOT of $artifactId locally"
			$DRY_RUN mvn -B -q -N install -DskipTests -Denforcer.skip ||
				log "WARNING: Local install of the next SNAPSHOT of $artifactId failed"
		fi
		first=

		$DRY_RUN wait_for_ci "$tag"
		$DRY_RUN wait_for_central "$groupId" "$artifactId" "$version"
	done

	cd "$rootDir" || die "Could not change to $rootDir"
	if test "$SKIP_PUSH"
	then
		log "All modules released; skipping push of the branch, as requested."
	else
		log "All modules released; pushing the branch"
		$DRY_RUN git push "$REMOTE" HEAD || die "Could not push the branch"
	fi
else
	# Single-project release mode.
	release_component "$VERSION" "$SKIP_PUSH"
fi
