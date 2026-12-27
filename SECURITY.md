# Security Policy

## Supported versions

Only the current `main` branch gets security fixes. Please update before
reporting, in case the problem is already fixed.

## Reporting a vulnerability

**Please do not open a public issue, discussion or pull request for a security
problem.**

Report it privately through GitHub instead:
[Report a vulnerability](https://github.com/daygle/r620-p4-fan/security/advisories/new).
Only the maintainer and the people added to the report can see it.

Please include:

- What an attacker could do, and what access they would need first
- The version or commit you tested
- Steps to reproduce it, or a small proof of concept
- Your Proxmox version and any settings you changed

Leave out real passwords, keys, tokens and personal data.

This is a small project, so there is no guaranteed response time. Please allow
time for a fix before sharing details publicly.

## Scope

The service runs as root on the Proxmox host, so reports about the install scripts, the
settings file, or how output from the VM is handled are welcome. Problems in Proxmox,
iDRAC or the NVIDIA driver should go to those vendors.
