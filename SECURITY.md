# Security policy

## Reporting a vulnerability

Please report security problems privately through GitHub's private vulnerability reporting:

<https://github.com/carlos-sarmiento/paperless-printer/security/advisories/new>

Do not open a public issue, pull request or discussion for a security bug.

Include what you found, how to reproduce it, and the image tag or commit you tested. You will
get an answer through the advisory.

## Supported versions

Only the latest image built from `master` (`ghcr.io/carlos-sarmiento/paperless-printer:latest`)
receives fixes.

## Scope

The printer accepts anonymous print jobs from the networks listed in `CUPS_ALLOW_FROM`; that
list is the access control. Reports about what an allowed client can do beyond printing a
document into `OUTPUT_DIR` (reading other jobs, changing configuration, writing outside the
output directory, escaping the container) are in scope.

Printing is anonymous, so a job's "owner" is only the user name the client sends, and any allowed
client can claim to own any job. The configuration therefore refuses, for everyone, the
operations that would let one client read or take over another's job: downloading a queued
document (`CUPS-Get-Document`), holding, releasing, restarting, moving or editing jobs. An
allowed client can still cancel a queued job it names; that is a known limit of anonymous
printing.

Problems in CUPS, cups-filters, Ghostscript or Avahi themselves belong upstream with those
projects, but tell us if this image's configuration makes them reachable.
