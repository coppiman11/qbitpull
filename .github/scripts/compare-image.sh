#!/usr/bin/env bash
# Compare the ingredients of a freshly built image with the published one.
#
#   compare-image.sh NEW_IMAGE PUBLISHED_IMAGE
#
# Ingredients: every Debian package and version, the Python version, every
# Python package and version, the app files, and the image settings (env,
# command, ports). Build dates are ignored, so two builds of the same
# software count as identical.
#
# Writes changed=true or changed=false to $GITHUB_OUTPUT and a readable
# report to $GITHUB_STEP_SUMMARY (the run's page on GitHub).
#
# Fails safe: if anything goes wrong, or the published image is older than
# MAX_AGE_DAYS (default 30), the answer is changed=true, so a security update
# is never skipped because of a problem here.
set -uo pipefail

NEW="$1"
OLD="$2"
MAX_AGE_DAYS="${MAX_AGE_DAYS:-30}"
SUMMARY="${GITHUB_STEP_SUMMARY:-/dev/null}"

decide() {  # $1 = true|false, $2 = reason
    echo "changed=$1" >> "${GITHUB_OUTPUT:-/dev/null}"
    echo "Decision: changed=$1 ($2)"
    echo "**Publish: $([ "$1" = true ] && echo yes || echo no)**: $2" >> "$SUMMARY"
    exit 0
}

ingredients() {
    docker image inspect --format \
        '{{range .Config.Env}}env {{.}}{{"\n"}}{{end}}cmd {{json .Config.Cmd}} {{json .Config.Entrypoint}}{{"\n"}}workdir {{.Config.WorkingDir}}{{"\n"}}ports {{json .Config.ExposedPorts}}' \
        "$1" || return 1
    # Each command writes to a file first, so a failure is not hidden by a pipe
    docker run --rm --entrypoint sh "$1" -c '
        set -e
        dpkg-query -W -f="deb \${Package} \${Version}\n" > /tmp/deb
        python --version > /tmp/py 2>&1
        pip list --format=freeze --disable-pip-version-check > /tmp/pip 2>/dev/null
        find /app -type f -not -path "/app/.qbitpull/*" | sort > /tmp/files
        [ -s /tmp/deb ] && [ -s /tmp/pip ] && [ -s /tmp/files ]
        cat /tmp/deb
        sed "s/^/python /" /tmp/py
        sed "s/^/pip /" /tmp/pip
        while read -r f; do echo "file $(sha256sum "$f")"; done < /tmp/files
    ' || return 1
}

docker pull -q "$OLD" > /dev/null 2>&1 \
    || decide true "could not fetch $OLD to compare against"

created=$(docker image inspect --format '{{.Created}}' "$OLD" 2>/dev/null) \
    || decide true "could not read the age of $OLD"
created_s=$(date -u -d "$created" +%s 2>/dev/null) \
    || decide true "could not read the age of $OLD ($created)"
age_days=$(( ( $(date -u +%s) - created_s ) / 86400 ))
echo "$OLD was built $age_days day(s) ago"

new_list=$(ingredients "$NEW" | sort) || decide true "could not list the new image"
old_list=$(ingredients "$OLD" | sort) || decide true "could not list $OLD"
# Sanity check: each list must hold real-looking entries, otherwise the
# listing itself is broken and the comparison cannot be trusted
looks_valid() {
    [ "$(grep -cE '^deb [a-z0-9][^ ]* [0-9][^ ]*$' <<< "$1")" -ge 50 ] &&
    [ "$(grep -cE '^pip [A-Za-z0-9_.-]+==[0-9]' <<< "$1")" -ge 2 ] &&
    [ "$(grep -cE '^file [0-9a-f]{64}  /app/' <<< "$1")" -ge 3 ] &&
    grep -qE '^python Python 3\.' <<< "$1"
}
looks_valid "$new_list" || decide true "the new image's ingredients list looks wrong"
looks_valid "$old_list" || decide true "the ingredients list of $OLD looks wrong"

changes=$(diff <(echo "$old_list") <(echo "$new_list") | grep -E '^[<>]' \
    | sed -e 's/^</  removed:/' -e 's/^>/  added:  /')

if [ -n "$changes" ]; then
    echo "Changes since $OLD:"; echo "$changes"
    { echo "Changes since \`$OLD\`:"; echo '```'; echo "$changes"; echo '```'; } >> "$SUMMARY"
    decide true "$(echo "$changes" | grep -c 'added:') ingredient(s) changed"
fi

if [ "$age_days" -ge "$MAX_AGE_DAYS" ]; then
    decide true "nothing changed, but $OLD is $age_days days old (monthly refresh)"
fi

decide false "nothing changed since $OLD ($age_days day(s) old)"
