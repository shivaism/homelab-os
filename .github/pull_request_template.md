- [ ] No secrets, keys, passwords or real hostnames in the diff (public keys are fine)
- [ ] Any key change adds or removes exactly the lines you intended
- [ ] `build` check passes on the pull request (it doesn't run for Markdown-only changes)
- [ ] New service users go in `rootfs/usr/lib/sysusers.d/`, not `useradd`
- [ ] Commit messages follow the conventional commits style used here
- [ ] Changes that affect the server are noted in this PR description, with the steps
      to apply them
