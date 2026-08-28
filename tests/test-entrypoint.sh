#!/bin/bash
set -euo pipefail

ACTION_ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TEST_ROOT=$(mktemp -d)
trap 'rm -rf "${TEST_ROOT}"' EXIT

# Deliberately not what git would pick on its own, so a hardcoded branch name fails here.
DEFAULT_BRANCH='next'
DEPLOY_IDENTITY='256 SHA256:deploy-fixture deploy (ED25519)'
FOREIGN_IDENTITY='256 SHA256:foreign-fixture foreign (ED25519)'

ORIGIN="${TEST_ROOT}/origin.git"
SOURCE="${TEST_ROOT}/source"
BUILD="${TEST_ROOT}/build"
RELEASE_KEY="${TEST_ROOT}/release_key"
ATTACKER_KEY="${TEST_ROOT}/attacker_key"
HOST_KEY="${TEST_ROOT}/host_key"

ssh-keygen -q -t ed25519 -N '' -C release-fixture -f "${RELEASE_KEY}"
ssh-keygen -q -t ed25519 -N '' -C attacker-fixture -f "${ATTACKER_KEY}"
ssh-keygen -q -t ed25519 -N '' -C host-fixture -f "${HOST_KEY}"
RELEASE_PUBLIC_KEY=$(<"${RELEASE_KEY}.pub")
HOST_PUBLIC_KEY=$(<"${HOST_KEY}.pub")
HOST_FP=$(ssh-keygen -lf "${HOST_KEY}.pub" | awk '{print $2}')

git init --bare -q "${ORIGIN}"
git --git-dir="${ORIGIN}" symbolic-ref HEAD "refs/heads/${DEFAULT_BRANCH}"
# The previous head is fetched by its hash, which GitHub allows and a bare repo does not
# until asked.
git --git-dir="${ORIGIN}" config uploadpack.allowAnySHA1InWant true
git init -q -b "${DEFAULT_BRANCH}" "${SOURCE}"
git -C "${SOURCE}" config user.name 'Release Test'
git -C "${SOURCE}" config user.email 'release@example.com'
git -C "${SOURCE}" config gpg.format ssh
git -C "${SOURCE}" config user.signingkey "${RELEASE_KEY}"
git -C "${SOURCE}" config commit.gpgsign true
git -C "${SOURCE}" remote add origin "${ORIGIN}"

mkdir -p "${SOURCE}/.github"
printf 'release@example.com %s\n' "$(<"${RELEASE_KEY}.pub")" \
    > "${SOURCE}/.github/allowed_signers"
printf 'base\n' > "${SOURCE}/artifact.txt"
git -C "${SOURCE}" add .github/allowed_signers artifact.txt
git -C "${SOURCE}" commit -q -m base
BASE_SHA=$(git -C "${SOURCE}" rev-parse HEAD)

printf 'release\n' > "${SOURCE}/artifact.txt"
git -C "${SOURCE}" commit -q -am release
RELEASE_SHA=$(git -C "${SOURCE}" rev-parse HEAD)
git -C "${SOURCE}" -c gpg.format=ssh -c user.signingkey="${RELEASE_KEY}" \
    tag -s release -m release
git -C "${SOURCE}" push -q origin "${DEFAULT_BRANCH}" refs/tags/release

# This tag carries an allowed-signers file that trusts itself. Verification must still
# reject it because the trust root comes from origin's default branch, not this commit.
printf 'attacker@example.com %s\n' "$(<"${ATTACKER_KEY}.pub")" \
    > "${SOURCE}/.github/allowed_signers"
printf 'attack\n' > "${SOURCE}/artifact.txt"
git -C "${SOURCE}" commit -q -am attack
ATTACK_SHA=$(git -C "${SOURCE}" rev-parse HEAD)
git -C "${SOURCE}" -c gpg.format=ssh -c user.signingkey="${ATTACKER_KEY}" \
    tag -s self-authorized -m self-authorized
git -C "${SOURCE}" push -q origin refs/tags/self-authorized

# A commit nobody signed, for the branch build that has to be refused.
git -C "${SOURCE}" checkout -q --detach "${RELEASE_SHA}"
printf 'unsigned\n' > "${SOURCE}/artifact.txt"
git -C "${SOURCE}" -c commit.gpgsign=false commit -q -am unsigned
UNSIGNED_SHA=$(git -C "${SOURCE}" rev-parse HEAD)
git -C "${SOURCE}" push -q origin "HEAD:refs/heads/unsigned-work"

# A push to the default branch that adds a key and signs itself with that same key. The
# signers file from before the push does not name it, so it must be refused.
git -C "${SOURCE}" checkout -q --detach "${RELEASE_SHA}"
printf 'attacker@example.com %s\n' "$(<"${ATTACKER_KEY}.pub")" \
    > "${SOURCE}/.github/allowed_signers"
printf 'self authorized\n' > "${SOURCE}/artifact.txt"
git -C "${SOURCE}" -c user.signingkey="${ATTACKER_KEY}" commit -q -am "self authorized push"
SELF_PUSH_SHA=$(git -C "${SOURCE}" rev-parse HEAD)
git -C "${SOURCE}" push -q origin "HEAD:refs/heads/self-authorized-push"

git clone -q "${ORIGIN}" "${BUILD}"

run_action() (
    local ref_type=$1
    local ref_name=$2
    local event_sha=$3
    local preloaded=$4
    local existing_agent=$5
    local signers_path=${6-.github/allowed_signers}
    local event_before=${7-}
    local case_home
    case_home=$(mktemp -d "${TEST_ROOT}/home.XXXXXX")

    : > "${case_home}/github_env"
    : > "${case_home}/agent_identities"
    [ -n "${preloaded}" ] && printf '%s\n' "${preloaded}" > "${case_home}/agent_identities"
    cd "${BUILD}"

    ssh-keyscan() {
        printf '[repo.example.test]:2222 %s\n' "${HOST_PUBLIC_KEY}"
    }
    ssh-agent() {
        if env | grep -Eq '^(INPUT_KEY|SSH_KEY)='; then
            echo 'private key leaked into ssh-agent environment' >&2
            return 42
        fi
        printf '%s\n' \
            "SSH_AUTH_SOCK=${case_home}/agent.sock; export SSH_AUTH_SOCK;" \
            'SSH_AGENT_PID=12345; export SSH_AGENT_PID;' \
            'echo Agent pid 12345;'
    }
    ssh-add() {
        local identities="${case_home}/agent_identities"
        if [ "${1:-}" = '-l' ]; then
            if [ ! -s "${identities}" ]; then
                echo 'The agent has no identities.'
                return 1
            fi
            cat "${identities}"
            return 0
        fi
        if [ "${1:-}" = '-' ]; then
            while IFS= read -r _; do :; done
            # A real agent replaces an identity it already holds instead of adding a second.
            grep -qxF "${DEPLOY_IDENTITY}" "${identities}" \
                || printf '%s\n' "${DEPLOY_IDENTITY}" >> "${identities}"
            return 0
        fi
        return 2
    }
    curl() {
        printf '[{"key":"fixture"}]\n'
    }
    jq() {
        while IFS= read -r _; do :; done
        printf '%s\n' "${RELEASE_PUBLIC_KEY}"
    }

    export HOME="${case_home}"
    export INPUT_HOST='repo.example.test:2222'
    export INPUT_KEY=$'dummy-private-key\r\n'
    export INPUT_FINGERPRINT="${HOST_FP}"
    export INPUT_REPOSITORY=''
    export INPUT_SIGNERS="${signers_path}"
    export INPUT_PULL='false'
    export INPUT_UNSIGNED='false'
    export GITHUB_EVENT_NAME='push'
    export GITHUB_REF_TYPE="${ref_type}"
    export GITHUB_REF_NAME="${ref_name}"
    export GITHUB_SHA="${event_sha}"
    export GITHUB_DEFAULT_BRANCH="${DEFAULT_BRANCH}"
    export GITHUB_EVENT_BEFORE="${event_before}"
    export GITHUB_REPOSITORY_OWNER='release-owner'
    export GITHUB_TOKEN='fixture-token'
    export GITHUB_ENV="${case_home}/github_env"
    unset INPUT_USER INPUT_HOST_FP INPUT_PATH INPUT_SNAPSHOTS INPUT_ARGS

    if [ "${existing_agent}" = true ]; then
        export SSH_AUTH_SOCK="${case_home}/existing-agent.sock"
    else
        unset SSH_AUTH_SOCK SSH_AGENT_PID
    fi

    source "${ACTION_ROOT}/entrypoint.sh"

    if [ -n "${INPUT_KEY+x}" ] || [ -n "${SSH_KEY+x}" ]; then
        echo 'private key remained in the shell environment' >&2
        return 1
    fi
    if [ "${GITHUB_TOKEN:-}" != 'fixture-token' ]; then
        echo 'GITHUB_TOKEN was modified by the action' >&2
        return 1
    fi
    if git config --local --get gpg.ssh.allowedSignersFile >/dev/null; then
        echo 'tag verification mutated the repository local Git configuration' >&2
        return 1
    fi
)

# The removed inputs are refused before anything else is looked at.
if (export INPUT_USER='mvn@repo.example.test'; bash "${ACTION_ROOT}/entrypoint.sh") \
    > "${TEST_ROOT}/user-input.log" 2>&1; then
    echo 'the removed user input was accepted' >&2
    exit 1
fi
grep -q "'user' is gone" "${TEST_ROOT}/user-input.log"

if (export INPUT_HOST_FP="${HOST_FP}"; bash "${ACTION_ROOT}/entrypoint.sh") \
    > "${TEST_ROOT}/host-fp-input.log" 2>&1; then
    echo 'the renamed host_fp input was accepted' >&2
    exit 1
fi
grep -q "'host_fp' is now 'fingerprint'" "${TEST_ROOT}/host-fp-input.log"

git -C "${BUILD}" checkout -q --detach "${RELEASE_SHA}"
run_action tag release "${RELEASE_SHA}" '' false
run_action tag release "${RELEASE_SHA}" '' false ''

if run_action tag release "${BASE_SHA}" '' false > "${TEST_ROOT}/moved-tag.log" 2>&1; then
    echo 'tag/event mismatch was accepted' >&2
    exit 1
fi
grep -q 'not event commit' "${TEST_ROOT}/moved-tag.log"

git -C "${BUILD}" checkout -q --detach "${BASE_SHA}"
if run_action tag release "${RELEASE_SHA}" '' false > "${TEST_ROOT}/wrong-checkout.log" 2>&1; then
    echo 'checkout/event mismatch was accepted' >&2
    exit 1
fi
grep -q 'checkout is' "${TEST_ROOT}/wrong-checkout.log"

git -C "${BUILD}" checkout -q --detach "${ATTACK_SHA}"
if run_action tag self-authorized "${ATTACK_SHA}" '' false > "${TEST_ROOT}/self-authorized.log" 2>&1; then
    echo 'self-authorized tag was accepted' >&2
    exit 1
fi
grep -q 'signature verification failed' "${TEST_ROOT}/self-authorized.log"

git -C "${BUILD}" checkout -q --detach "${RELEASE_SHA}"
if run_action branch work "${RELEASE_SHA}" "${FOREIGN_IDENTITY}" true > "${TEST_ROOT}/foreign-agent.log" 2>&1; then
    echo 'agent holding a foreign identity was accepted' >&2
    exit 1
fi
grep -q 'must hold this key and nothing else' "${TEST_ROOT}/foreign-agent.log"

# Running the action a second time in the same job finds its own key in the agent.
run_action branch work "${RELEASE_SHA}" "${DEPLOY_IDENTITY}" true

# A push to the default branch takes its signers from the head before the push.
run_action branch "${DEFAULT_BRANCH}" "${RELEASE_SHA}" '' false .github/allowed_signers "${BASE_SHA}"

git -C "${BUILD}" checkout -q --detach "${UNSIGNED_SHA}"
if run_action branch unsigned-work "${UNSIGNED_SHA}" '' false > "${TEST_ROOT}/unsigned-commit.log" 2>&1; then
    echo 'unsigned commit was accepted' >&2
    exit 1
fi
grep -q 'signature verification failed' "${TEST_ROOT}/unsigned-commit.log"

git -C "${BUILD}" checkout -q --detach "${SELF_PUSH_SHA}"
if run_action branch "${DEFAULT_BRANCH}" "${SELF_PUSH_SHA}" '' false \
    .github/allowed_signers "${RELEASE_SHA}" > "${TEST_ROOT}/self-push.log" 2>&1; then
    echo 'a push that authorized its own key was accepted' >&2
    exit 1
fi
grep -q 'signature verification failed' "${TEST_ROOT}/self-push.log"

echo 'entrypoint tests: ok'
