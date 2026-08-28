#!/bin/bash
set -euo pipefail

# This action prepares a runner and then gets out of the way. It never runs Maven:
# the workflow's own deploy step does that, and this makes it succeed.

# --- Inputs v1 had and v2 does not ---

# These are declared in action.yml only to be refused here. GitHub drops an undeclared input
# with a warning and carries on, which would silently ignore a workflow still asking for the
# v1 behaviour.
V1_INPUTS=""
if [ -n "${INPUT_PATH:-}" ]; then
    V1_INPUTS="${V1_INPUTS} path"
fi
if [ -n "${INPUT_SNAPSHOTS:-}" ]; then
    V1_INPUTS="${V1_INPUTS} snapshots"
fi
if [ -n "${INPUT_ARGS:-}" ]; then
    V1_INPUTS="${V1_INPUTS} args"
fi
if [ -n "${V1_INPUTS}" ]; then
    echo "Error: this workflow still uses v1 inputs:${V1_INPUTS}"
    echo
    echo "v2 does not deploy. It prepares the runner, and the workflow runs its own deploy:"
    echo "  - path, snapshots: where a key may write is the forced command on the server"
    echo "  - args:            belongs on your own 'run: ./mvnw deploy ...' line"
    echo
    echo "https://github.com/martinpaljak/maven-ssh-deploy/wiki/Upgrade#from-v1-to-v2"
    exit 1
fi

# The pom names the user in its m2ssh:// url, and nothing here ever connects, so the input
# said the same thing twice and neither copy was read.
if [ -n "${INPUT_USER:-}" ]; then
    echo "Error: 'user' is gone. Only the host is needed here, to pin its key:"
    echo "  host: mvn.example.com"
    echo "Who publishes stays in the m2ssh:// url in your pom."
    exit 1
fi

if [ -n "${INPUT_HOST_FP:-}" ]; then
    echo "Error: 'host_fp' is now 'fingerprint'."
    exit 1
fi

# Validate required inputs
: "${INPUT_KEY:?Error: 'key' input is required}"
: "${INPUT_HOST:?Error: 'host' input is required}"
: "${INPUT_FINGERPRINT:?Error: 'fingerprint' input is required}"

# Validate fingerprint format (SHA256 base64, 43 chars)
if [[ ! "${INPUT_FINGERPRINT}" =~ ^SHA256:[A-Za-z0-9+/]{43}=?$ ]]; then
    echo "Error: Invalid fingerprint format. Expected SHA256:... (base64)"
    exit 1
fi

# Validate GitHub environment
: "${GITHUB_EVENT_NAME:?Error: not running in GitHub Actions}"
: "${GITHUB_REF_TYPE:?Error: not running in GitHub Actions}"
: "${GITHUB_ENV:?Error: not running in GitHub Actions}"

SSH_KEY="${INPUT_KEY}"
# GitHub exports the input, so the key would otherwise reach every child process this
# step runs. From here it lives only in a shell variable, until ssh-add has taken it.
unset INPUT_KEY
HOST_FP="${INPUT_FINGERPRINT}"

# The agent has to outlive this step, so only the scratch directory is cleaned up here.
TMPDIR_WORK=$(mktemp -d)
cleanup() {
    rm -rf "${TMPDIR_WORK:-}" 2>/dev/null || true
}
trap cleanup EXIT

# --- Security Guards ---

# A guard that trips fails the job. Setting up nothing and exiting 0 would leave the
# workflow's own deploy step to fail later with an ssh error that explains nothing.

if [[ "${GITHUB_EVENT_NAME}" == pull_request* ]]; then
    if [ "${INPUT_PULL:-false}" != "true" ]; then
        echo "Error: refusing to set up publishing for a pull request."
        echo "A pull request from a fork cannot see secrets in the first place, so reaching"
        echo "this step with a key means the workflow is not configured the way its author"
        echo "thinks. Set 'pull: true' if this is deliberate."
        exit 1
    fi
    echo "Warning: setting up publishing on a pull request (explicitly allowed)"
fi

# Nothing unsigned is published: a tag build verifies the tag, any other build verifies the
# commit, both against signers that the pushed ref had no way to write.
if [ "${INPUT_UNSIGNED:-false}" != "true" ]; then
    : "${GITHUB_REF_NAME:?Error: not running in GitHub Actions}"
    : "${GITHUB_SHA:?Error: not running in GitHub Actions}"
    SIGNERS_FILE="${TMPDIR_WORK}/allowed_signers"
    if [ -n "${INPUT_SIGNERS:-}" ]; then
        : "${GITHUB_DEFAULT_BRANCH:?Error: could not determine the base repository default branch}"
        SIGNERS_PATH="${INPUT_SIGNERS}"

        # Which commit the file is read from is the whole guard. A tag, or a push to any
        # other branch, cannot move the default branch, so its current tip serves. A push
        # to the default branch does move it, so the tip from before that push is used
        # instead: a key the push itself adds counts only once a key that was already
        # trusted has signed it in.
        if [ "${GITHUB_REF_TYPE}" == "tag" ] || [ "${GITHUB_REF_NAME}" != "${GITHUB_DEFAULT_BRANCH}" ]; then
            SIGNERS_SOURCE="refs/heads/${GITHUB_DEFAULT_BRANCH}"
            ROOT_NAME="${GITHUB_DEFAULT_BRANCH}"
        else
            : "${GITHUB_EVENT_BEFORE:?Error: the push event named no previous head}"
            if [[ "${GITHUB_EVENT_BEFORE}" =~ ^0+$ ]]; then
                echo "Error: ${GITHUB_DEFAULT_BRANCH} was created by this push, so there is no"
                echo "earlier '${SIGNERS_PATH}' to trust. Set 'unsigned: true' for this one push."
                exit 1
            fi
            SIGNERS_SOURCE="${GITHUB_EVENT_BEFORE}"
            ROOT_NAME="${GITHUB_DEFAULT_BRANCH} as it stood at ${GITHUB_EVENT_BEFORE:0:7}"
        fi
        if ! git fetch --no-tags origin "${SIGNERS_SOURCE}"; then
            echo "Error: could not fetch ${SIGNERS_SOURCE}"
            exit 1
        fi
        BASE_COMMIT=$(git rev-parse --verify 'FETCH_HEAD^{commit}')
        if ! git show "${BASE_COMMIT}:${SIGNERS_PATH}" > "${SIGNERS_FILE}"; then
            echo "Error: could not read '${SIGNERS_PATH}' from ${ROOT_NAME}"
            exit 1
        fi
        if [ ! -s "${SIGNERS_FILE}" ]; then
            echo "Error: '${SIGNERS_PATH}' is empty on ${ROOT_NAME}"
            exit 1
        fi
        TRUST_DESCRIPTION="a key in ${SIGNERS_PATH} on ${ROOT_NAME}"
    else
        : "${GITHUB_REPOSITORY_OWNER:?Error: could not determine the repository owner}"
        : "${GITHUB_TOKEN:?Error: GITHUB_TOKEN is required to discover signing keys}"
        SIGNERS_URL="https://api.github.com/users/${GITHUB_REPOSITORY_OWNER}/ssh_signing_keys"
        if ! KEYS=$(curl -sf \
            -H "Authorization: Bearer ${GITHUB_TOKEN}" \
            -H 'Accept: application/vnd.github+json' \
            "${SIGNERS_URL}" | jq -r '.[].key'); then
            echo "Error: could not fetch SSH signing keys for ${GITHUB_REPOSITORY_OWNER}"
            exit 1
        fi
        if [ -z "${KEYS}" ]; then
            echo "Error: ${GITHUB_REPOSITORY_OWNER} has no SSH signing keys on GitHub."
            echo "An organization has none of its own, so name a file with the 'signers' input."
            exit 1
        fi
        while IFS= read -r key; do
            [ -n "${key}" ] && echo "${GITHUB_REPOSITORY_OWNER} ${key}" >> "${SIGNERS_FILE}"
        done <<< "${KEYS}"
        TRUST_DESCRIPTION="a GitHub SSH signing key for ${GITHUB_REPOSITORY_OWNER}"
    fi

    # A signature covers a tree, and only the checked-out tree is what the deploy step
    # will publish, so the two have to be the commit the event named.
    HEAD_COMMIT=$(git rev-parse --verify 'HEAD^{commit}')
    if [ "${HEAD_COMMIT}" != "${GITHUB_SHA}" ]; then
        echo "Error: checkout is ${HEAD_COMMIT}, not event commit ${GITHUB_SHA}"
        exit 1
    fi

    if [ "${GITHUB_REF_TYPE}" == "tag" ]; then
        TAG_NAME="${GITHUB_REF_NAME}"
        # A shallow checkout carries the commit but not the tag object holding the signature.
        if ! git fetch --no-tags origin "refs/tags/${TAG_NAME}"; then
            echo "Error: could not fetch tag '${TAG_NAME}'"
            exit 1
        fi
        TAG_COMMIT=$(git rev-parse --verify 'FETCH_HEAD^{commit}')
        if [ "${TAG_COMMIT}" != "${GITHUB_SHA}" ]; then
            echo "Error: tag '${TAG_NAME}' now points to ${TAG_COMMIT}, not event commit ${GITHUB_SHA}"
            exit 1
        fi
        if ! git -c gpg.ssh.allowedSignersFile="${SIGNERS_FILE}" verify-tag FETCH_HEAD 2>&1; then
            echo "Error: tag '${TAG_NAME}' signature verification failed."
            echo "It must be signed by ${TRUST_DESCRIPTION}."
            exit 1
        fi
        echo "Tag '${TAG_NAME}' verified against ${TRUST_DESCRIPTION}."
    else
        if ! git -c gpg.ssh.allowedSignersFile="${SIGNERS_FILE}" verify-commit "${GITHUB_SHA}" 2>&1; then
            echo "Error: commit ${GITHUB_SHA} signature verification failed."
            echo "It must be signed by ${TRUST_DESCRIPTION}."
            exit 1
        fi
        echo "Commit ${GITHUB_SHA} verified against ${TRUST_DESCRIPTION}."
    fi
fi

# --- Input Parsing ---

# A whole authority pasted out of the pom's m2ssh:// url loses the part that is not a host.
SSH_HOST="${INPUT_HOST##*@}"
SSH_PORT="22"
if [[ "${SSH_HOST}" == *":"* ]]; then
    SSH_PORT="${SSH_HOST##*:}"
    SSH_HOST="${SSH_HOST%%:*}"
fi

if ! [[ "$SSH_PORT" =~ ^[0-9]+$ ]]; then
    echo "Error: Invalid SSH port '$SSH_PORT'. Port must be numeric."
    exit 1
fi

# --- SSH Host Fingerprint Verification ---

echo "Verifying host key for ${SSH_HOST}:${SSH_PORT}..."
mkdir -p ~/.ssh
chmod 700 ~/.ssh

# Scanning is one network round trip against a host that may be busy, and a publish that
# fails because of a dropped packet is a publish nobody trusts. Three tries, then give up.
for attempt in 1 2 3; do
    ssh-keyscan -p "${SSH_PORT}" "${SSH_HOST}" 2>/dev/null > "${TMPDIR_WORK}/scanned_keys" || true
    [ -s "${TMPDIR_WORK}/scanned_keys" ] && break
    [ "$attempt" -lt 3 ] && sleep 2
done

if [ ! -s "${TMPDIR_WORK}/scanned_keys" ]; then
    echo "Error: Could not scan keys from ${SSH_HOST}:${SSH_PORT}"
    exit 1
fi

MATCH_FOUND=0
while IFS= read -r line; do
    echo "$line" > "${TMPDIR_WORK}/single_key"
    FP_LINE=$(ssh-keygen -lf "${TMPDIR_WORK}/single_key" 2>/dev/null) || continue
    FP_HASH=$(echo "$FP_LINE" | awk '{print $2}')
    if [ "$FP_HASH" = "${HOST_FP}" ]; then
        echo "Verified: $FP_LINE"
        cat "${TMPDIR_WORK}/single_key" >> ~/.ssh/known_hosts
        MATCH_FOUND=1
    fi
done < "${TMPDIR_WORK}/scanned_keys"

if [ "$MATCH_FOUND" -eq 0 ]; then
    echo "Error: No key matching fingerprint ${HOST_FP}"
    echo "Scanned fingerprints:"
    while IFS= read -r line; do
        echo "$line" > "${TMPDIR_WORK}/single_key"
        ssh-keygen -lf "${TMPDIR_WORK}/single_key" 2>/dev/null || true
    done < "${TMPDIR_WORK}/scanned_keys"
    exit 1
fi

chmod 600 ~/.ssh/known_hosts

# --- SSH Agent ---

# The key goes into an agent and never onto disk. An agent already running for this job
# is reused; otherwise one is started here and named in the job environment, so the steps
# that follow this one inherit it.
if [ -z "${SSH_AUTH_SOCK:-}" ]; then
    if ! AGENT_ENV=$(ssh-agent -s); then
        echo "Error: could not start an ssh agent"
        exit 1
    fi
    eval "${AGENT_ENV}" > /dev/null
    if [ -z "${SSH_AUTH_SOCK:-}" ]; then
        echo "Error: ssh-agent started but named no socket"
        exit 1
    fi
    echo "SSH_AUTH_SOCK=${SSH_AUTH_SOCK}" >> "${GITHUB_ENV}"
    echo "SSH_AGENT_PID=${SSH_AGENT_PID}" >> "${GITHUB_ENV}"
    echo "Started an ssh agent for this job."
else
    echo "Using the ssh agent already running for this job."
fi

if ! ssh-add - <<< "${SSH_KEY//$'\r'/}"; then
    echo "Error: the agent refused the key. Check that the secret holds a complete private key."
    exit 1
fi
unset SSH_KEY

# The agent is shared with the steps that follow. Adding a key the agent already holds
# replaces it, so a second identity here belongs to somebody else: ssh would offer it
# first and a server that counts authentication attempts may never reach this key.
AGENT_KEYS="${TMPDIR_WORK}/agent_keys"
if ! ssh-add -l > "${AGENT_KEYS}" 2>&1 || [ "$(wc -l < "${AGENT_KEYS}")" -ne 1 ]; then
    echo "Error: the ssh agent must hold this key and nothing else:"
    cat "${AGENT_KEYS}"
    exit 1
fi

# --- Maven settings.xml, for the core extension route only ---

# A project that declares the extension in its pom needs nothing here: the pom names the
# repository as well. A project that declares it in .mvn/extensions.xml does, because a
# core extension is resolved before any pom is read.
if [ -n "${INPUT_REPOSITORY:-}" ]; then
    if ! command -v python3 &> /dev/null; then
        echo "Error: python3 is required to merge settings.xml"
        exit 1
    fi
    python3 "$(dirname "$0")/settings.py" "${INPUT_REPOSITORY}"
fi

echo "Ready: ${SSH_HOST}:${SSH_PORT}"
echo "Publishing is now the workflow's own step, such as: ./mvnw -B deploy"
