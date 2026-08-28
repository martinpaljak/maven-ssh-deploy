# maven-ssh-deploy

[![MIT licensed](https://img.shields.io/badge/license-MIT-blue.svg)](https://github.com/martinpaljak/maven-ssh-deploy/blob/main/LICENSE)
&nbsp;[![Made in Estonia](https://img.shields.io/badge/Made_in-Estonia-blue)](https://estonia.ee)

> Set up a GitHub runner to publish Maven artifacts over ssh. Then run your own deploy.

This action doesn't deploy anything. It hands the runner an ssh key, pins the server's host key,
and gets out of the way, leaving your `./mvnw deploy` to run on its own. What you publish, when,
and with which arguments stays in your workflow, where you can see it.

The server, the protocol and the Maven side are [m2ssh](https://github.com/martinpaljak/m2ssh).

```yaml
name: Deploy
on:
  push:
    branches:
      - next
    tags:
      - 'v*'

permissions:
  contents: read

jobs:
  deploy:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v7
      - uses: actions/setup-java@v6
        with:
          distribution: temurin
          java-version: 17

      - uses: martinpaljak/maven-ssh-deploy@v2
        with:
          host: mvn.javacard.pro
          key: ${{ secrets.SSH_KEY }}
          fingerprint: SHA256:auiF3nHWvDmvq2stDl+QEECCqMcDp+FY1/bDRnvxpRw

      - run: ./mvnw -B deploy
```

A push publishes a snapshot, a `v*` tag publishes a release. The tag has to carry your signature;
the branch push does not.

> [!TIP]
> Pin the action to a commit hash instead of a tag. You're handing it a deploy key.

## What it does

    1  refuse to run    a pull request from a fork, unless you set pull: true
    2  verify signing   the tag on a tag build, the commit otherwise, unless unsigned: true
    3  pin the host     ssh-keyscan, keep only the key matching the fingerprint
    4  load the key     into an agent, from the secret, never onto disk
    5  settings.xml     only if you asked for it with the repository input

It never runs Maven and ships no binary of its own. Your pom declares the extension that speaks
the protocol, and the repository it uses.

Since the deploy is your own step, do whatever you like there:

```yaml
- run: ./mvnw -B deploy -pl '!:my-cli'
- run: ./mvnw -B release:perform
```

## Inputs

| Input | Required | Description |
|-------|----------|-------------|
| `host` | Yes | SSH host to pin (can be `host:port`) |
| `key` | Yes | SSH private key |
| `fingerprint` | Yes | SSH host fingerprint (`SHA256:...`) |
| `repository` | No | https url to add as a plugin repository in `settings.xml`, if you use `.mvn/extensions.xml` |
| `signers` | No | Path to an OpenSSH allowed signers file, read from the default branch; defaults to the repository owner's GitHub signing keys |
| `pull` | No | Allow pull requests (default: `false`) |
| `unsigned` | No | Skip signature verification (default: `false`) |

## Migrating from v1

`path`, `snapshots` and `args` are gone, and passing any of them **fails the step**. They're still
declared so a workflow asking for v1 behaviour stops outright, instead of getting a warning nobody
reads.

```yaml
# v1, which deployed for you
- uses: martinpaljak/maven-ssh-deploy@v1
  with:
    user: mvn@mvn.javacard.pro
    key: ${{ secrets.SSH_KEY }}
    host_fp: SHA256:auiF3n...
    path: releases
    snapshots: SNAPSHOTS
    args: -pl '!:my-cli'

# v2, which sets up the runner
- uses: martinpaljak/maven-ssh-deploy@v2
  with:
    host: mvn.javacard.pro
    key: ${{ secrets.SSH_KEY }}
    fingerprint: SHA256:auiF3n...
- run: ./mvnw -B deploy -pl '!:my-cli'
```

`path` and `snapshots` have no replacement here: where your key may write is the forced command in
`authorized_keys`, and your workflow doesn't get a say. You also need an `m2ssh://` url
in `<distributionManagement>` and the extension in your pom - the full walkthrough, server
included, is [Upgrade](https://github.com/martinpaljak/maven-ssh-deploy/wiki/Upgrade#from-v1-to-v2)
in the wiki.

## What your pom declares

Everything about where artifacts go lives in your pom, not here:

```xml
<pluginRepositories>
  <pluginRepository>
    <id>javacard-pro</id>
    <url>https://mvn.javacard.pro/public/</url>
    <snapshots><enabled>false</enabled></snapshots>
  </pluginRepository>
</pluginRepositories>

<build>
  <extensions>
    <extension>
      <groupId>pro.javacard.maven</groupId>
      <artifactId>m2ssh</artifactId>
      <version>26.08.28</version>
    </extension>
  </extensions>
</build>

<distributionManagement>
  <repository>
    <id>javacard-pro</id>
    <url>m2ssh://mvn@mvn.javacard.pro</url>
  </repository>
</distributionManagement>
```

Maven resolves a build extension the way it resolves a plugin, so the repository holding it goes in
`<pluginRepositories>` and not `<repositories>`. One `m2ssh://` url covers both kinds of publish:
Maven falls back to `<repository>` for a snapshot when no `<snapshotRepository>` is declared, and
the server puts it in the tree that key's line grants.

Only `deploy` reads `<distributionManagement>`, so anyone who clones your project and builds it
gets an ordinary Maven build. The extension comes over https like any other artifact.

Declaring the extension in `.mvn/extensions.xml` instead gets you the resolver transporter rather
than the wagon. Maven resolves that one before it reads any pom, so the repository has to be in
`settings.xml`; the `repository` input sets it.

## Security

> [!CAUTION]
> Pull requests from forks can expose secrets - refused by default. Set `pull: true` only if you
> know why you're doing it.

- **An unsigned ref fails the job.** A tag build needs an SSH signature on the tag, every other build
  needs one on the commit, by one of the repository owner's GitHub SSH signing keys. Set `signers`
  to use an OpenSSH `allowed_signers` file from the repository instead. `unsigned: true` skips the
  check. This gates the setup, not the publish: the deploy step is still your own, and what a key
  may write stays the server's call.
- **The signers file is never the one you are pushing.** For a tag, or a push to any branch other
  than the default one, it comes from the default branch, which that push cannot move. For a push
  to the default branch it comes from the head the branch had *before* the push. So a push that
  adds a key is trusted only once a key that was already listed has signed it in, and no tag or
  push can add the key that verifies it.
- **The host is pinned.** Only a key matching `fingerprint` reaches `known_hosts`; a mismatch prints
  every fingerprint it saw and fails instead of trusting it on first use.
- **Your key never touches disk.** Its exported input is cleared before child processes run, its
  shell copy is cleared immediately after `ssh-add`, and later steps inherit only the agent socket.
  It reuses an agent already running for this job, as long as this key ends up the only identity
  in it.
- **A guard that trips fails the job.** Setting up nothing and exiting happily would leave your own
  deploy step to die later with an ssh error that tells you nothing.
- **What your key may write, and where, is the server's call**, not this action's. The forced
  command sets the path prefix, and whether the session takes releases, snapshots or both:

```
restrict,command="/usr/local/bin/m2ssh server /srv/maven --prefix pro.javacard --releases --snapshots --principal ci@example.com" ssh-ed25519 AAAA... ci
```

Nothing a tampered workflow says reaches that decision. Which versions a key may write is a per-key
policy: a runner key confined to snapshots with releases cut from your workstation, two runner keys
where only the tag build is given the one that takes releases, or a single key that takes both.

> [!CAUTION]
> A run uses the workflow file from the ref that triggered it, so a pushed ref supplies both the
> signature and the workflow that checks it. **A tag carrying `unsigned: true` skips its own check,
> and the job still gets the key.**

Whoever may push a ref you deploy from settles whether the check runs at all, and no input here
changes that. Protect those refs, or keep the key out of their reach: an environment whose
deployment rule names only your release tags refuses a job from any other ref before it starts, so
no step runs and no secret is handed out.

The optional `signers` file uses the OpenSSH `allowed_signers` format:

```
release@example.com ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAA... release
```

Without `signers`, keys added at [github.com/settings/keys](https://github.com/settings/keys) are the
DWIM trust source and also give tags the "Verified" badge. With `signers`, the repository file is
the action's trust source; GitHub's key registration only controls the badge.

> [!IMPORTANT]
> Whatever GitHub signs for you cannot be verified here. The merge button, the web editor and the
> API all sign with GitHub's own GPG key, and a pull request builds a merge commit GitHub does not
> sign at all, while an `allowed_signers` file only speaks ssh. Rebase, or merge on your machine.

An organization has no signing keys of its own, so an organization's repository has to set
`signers`. Commit that file before you commit the workflow: it is read from the head the default
branch had before the push being verified, so a push introducing both has nothing to check against
yet.

## Publishing from your workstation

No action needed: `~/.ssh/config` says which key, `~/.m2/settings.xml` says where artifacts come
from, and `./mvnw deploy` does the rest. See the
[m2ssh README](https://github.com/martinpaljak/m2ssh#workstation-setup).

## v1

v1 staged your build locally and rsynced it to a server running `rrsync`. It lives on the `main`
branch and keeps working for anyone pinned to `@v1`. It is not maintained.
