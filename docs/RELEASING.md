# Release runbook

How to publish a PhotonHTTP release: the GitHub release, the Linux packages, the Homebrew formula
and the website. About 1 to 2 hours, most of it builds and tests.

**Before you start:** publishing needs Brennan's approval for that version. Steps 1 to 4 are local
and can be undone. **From step 5 on, everything is public.**

| | Step | Public? |
|---|---|---|
| 1 | Check that `main` is ready | |
| 2 | Set the version | |
| 3 | Test on macOS and Linux | |
| 4 | Build and check the files | |
| 5 | Push and tag | yes |
| 6 | Publish the GitHub release | yes |
| 7 | Update the Homebrew tap | yes |
| 8 | Update the website | yes |
| 9 | Check it as a user would | |
| 10 | Update our servers and tell people | |

The order matters. The installer and Homebrew download from the GitHub release, so it has to be
complete before the formula and the website name the new version.

## What you need

- `gh` signed in with push access to `brennanMKE/PhotonHTTP` and `brennanMKE/homebrew-tap`.
- `brew install nfpm` (builds the `.deb` and `.rpm` files).
- A swift.org toolchain of the version named in `scripts/linux/build-ubuntu.sh` (installed with
  swiftly), for the Linux builds. Xcode's toolchain can't cross-compile.
- SSH access to `yoyo` (Linux tests) and to `deploy@lumen.sstools.co` (the website).

The commands use these variables. Set them in every new shell:

```bash
export V=0.1.1            # the version being released
export PREV=0.1.0         # the one before it
cd ~/Developer/brennanMKE/PhotonHTTP
```

**Choosing the version:** add 1 to the patch number. Change the minor or major number only when
Brennan says so.

## 1. Check that `main` is ready

```bash
git fetch --tags origin && git status --short --branch
git log --oneline $PREV..main
grep -lE '^\| \*\*Status\*\* \| (open|in-progress)' issues/02*.md   # older open ones are historical
```

- Every change for this release is committed. `main` is not behind `origin/main`.
- Every source file the build needs is tracked: `git status` lists no `??` under `Sources/`,
  `scripts/` or `packaging/`. In 0.1.0 `Sources/Photon/Version.swift` was left out, so the tag
  can't build the published binaries (#0266).
- The website matches the guides: `scripts/build-website.sh` changes nothing. Otherwise commit
  `Website/` first (`Website: regenerate the docs`), so step 2 changes only version numbers.
- No open issue should block the release. Look at security issues first.

**If the release fixes a security problem,** the pushed commits show how to exploit it. Do steps
1 to 4 completely before pushing, then steps 5 to 8 without a break.

## 2. Set the version

Three files name it: the binary's version and the download examples in two guides.

```bash
sed -i '' "s/current = \"$PREV\"/current = \"$V\"/" Sources/Photon/Version.swift
sed -i '' "s/${PREV//./\\.}/$V/g" docs/guide/install.md docs/guide/linux.md
scripts/build-website.sh
git diff --stat                # read the diff: only version numbers should change here
git grep -nF "$PREV" -- Sources docs/guide scripts packaging Website    # nothing should be left
git add Sources/Photon/Version.swift docs/guide Website
git commit -m "PhotonHTTP $V" -m "Co-Authored-By: …"      # the trailer AGENTS.md asks for
```

Don't use `git add -A`: the working tree often holds unrelated changes.

## 3. Test on macOS and Linux

Run both at the same time. They use different machines.

```bash
scripts/check-shared-locks.sh
scripts/guarded.sh -t 900 -- swift build -j 2 --build-tests
scripts/guarded.sh -t 900 -- swift test -j 2 --skip-build
```

```bash
git archive HEAD | ssh yoyo "mkdir -p /srv/yoyo-data/Developer/PhotonHTTP-$V && tar xf - -C /srv/yoyo-data/Developer/PhotonHTTP-$V"
ssh yoyo ". ~/.local/share/swiftly/env.sh; cd /srv/yoyo-data/Developer/PhotonHTTP-$V &&
  nice swift build -j 3 --build-tests && nice swift test -j 3 --skip-build"
```

Both must pass. A timing test that fails on a busy Mac may be rerun alone (`--filter NAME`, five
times). If it still fails, stop. Remove the folder on `yoyo` afterwards.

## 4. Build and check the files

Build in a clean worktree, so nothing uncommitted can get into a release:

```bash
W=.claude/worktrees/release-$V
git worktree add --detach $W main
# Reuse the Linux SDK cache of the last release (saves a long download; copies nothing on APFS).
mkdir -p $W/.build && cp -Rc .claude/worktrees/release-$PREV/.build/linux-sdk $W/.build/
cd $W
scripts/release/build-artifacts.sh $V
git status --short             # must print nothing
```

`dist/$V/` now holds eight files:

| File | For |
|---|---|
| `photon-$V-macos-universal.tar.gz` | macOS 15+, Apple Silicon and Intel. Homebrew and the installer |
| `photon-$V-linux-x86_64.tar.gz`, `photon-$V-linux-aarch64.tar.gz` | Linux with glibc 2.38+. Homebrew and the installer |
| `photon_${V}_amd64.deb`, `photon_${V}_arm64.deb` | Debian, Ubuntu |
| `photon-$V-1.x86_64.rpm`, `photon-$V-1.aarch64.rpm` | Fedora and other RPM distributions |
| `SHA256SUMS` | Checksums of the other seven |

The script checks the macOS binary's version and both of its architectures. Check the Linux ones
yourself, by running them:

```bash
(cd dist/$V && shasum -a 256 -c SHA256SUMS)
for t in "yoyo aarch64" "deploy@lumen.sstools.co x86_64"; do set -- ${=t}      # zsh; in bash: set -- $t
  tar -xzOf dist/$V/photon-$V-linux-$2.tar.gz photon-$V-linux-$2/photon |
    ssh $1 'f=$(mktemp) && cat > $f && chmod +x $f && $f --version; rm -f $f'
done                                                          # photon $V, twice
```

If the packaging changed (`packaging/`), install the `.deb` on a test machine too, over the
previous version: the service must restart and `/etc/photon/http-config.json` must keep its edits.

**A problem found here costs nothing.** Fix it on `main`, remove the worktree and start again from
step 3.

## 5. Push and tag

Get Brennan's approval for this version, if you don't have it yet. Then, from the main checkout:

```bash
cd ~/Developer/brennanMKE/PhotonHTTP
[ "$(git -C .claude/worktrees/release-$V rev-parse HEAD)" = "$(git rev-parse main)" ] && echo same commit
git push origin main
git tag -a $V -m "PhotonHTTP $V" main
git push origin $V
```

`same commit` must print: the tag has to name exactly what was built. Tags have no `v` prefix.
Never move or reuse a pushed tag.

## 6. Publish the GitHub release

Write the notes in `dist/notes-$V.md` of the release worktree, starting from the last ones
(`gh release view $PREV --json body -q .body`): the install commands and file table with the new
version, then the changes with their issue numbers. Put security fixes first, saying who is
affected and what to do.

Create it as a draft, so nobody can download an incomplete release:

```bash
cd .claude/worktrees/release-$V
gh release create $V --verify-tag --draft --title "PhotonHTTP $V" --notes-file dist/notes-$V.md dist/$V/*
gh release view $V --json assets -q '.assets[].name' | wc -l        # 8
gh release edit $V --draft=false --latest
curl -fsSLI -o /dev/null -w '%{url_effective}\n' https://github.com/brennanMKE/PhotonHTTP/releases/latest
```

The last command must end in `/tag/$V`. The installer finds the version that way.

**The Linux packages are published with this step.** People download them from the release page.
There is no apt or dnf repository yet (#0255), so `apt upgrade` doesn't update Photon. When there
is one, its update belongs here.

## 7. Update the Homebrew tap

The formula is generated from `SHA256SUMS`; don't edit it by hand. It works for macOS and Linux.

```bash
# still in the release worktree
TAP=$(brew --repository brennanMKE/tap)      # not there? brew tap brennanMKE/tap
git -C $TAP pull --ff-only
scripts/release/homebrew-formula.sh $V > $TAP/Formula/photon.rb
chmod a+r $TAP/Formula/photon.rb             # a 077 umask makes it 600
git -C $TAP diff                             # version, 3 URLs, 3 checksums
brew style brennanMKE/tap/photon             # 3 known notes: description length, url and sha256 order
brew install brennanMKE/tap/photon || brew upgrade brennanMKE/tap/photon
brew test brennanMKE/tap/photon
photon --version
```

When the `service` block changed, try it too: `brew services start photon`, open
<http://127.0.0.1:8080>, then `brew services stop photon`.

```bash
git -C $TAP commit -m "photon $V" -- Formula/photon.rb
git -C $TAP push origin main
```

The tap also holds `belfry.rb`, which belongs to the Belfry project. Leave it alone.

## 8. Update the website

`photon-http.sstools.co` and `swift.sstools.co` are served from one folder on `lumen`. Step 2
already regenerated the pages, including the Install page and the copy of `install.sh`.

```bash
cd ~/Developer/brennanMKE/PhotonHTTP
scripts/build-website.sh && git status --short Website     # nothing: it's committed already
scripts/deploy-website.sh --dry-run                        # read what would change or be deleted
scripts/deploy-website.sh                                  # uploads, then checks every link
```

`Website/index.html` is written by hand. Edit it (before step 5) if the release adds something the
home page should mention.

## 9. Check it as a user would

```bash
curl -fsSL https://photon-http.sstools.co/install.sh | bash -s -- --prefix $(mktemp -d)   # reports $V
brew update && brew info brennanMKE/tap/photon | head -1                                  # $V
curl -fsS https://photon-http.sstools.co/docs/install.html | grep -c "$V"                 # not 0
git describe --tags main                                                                  # $V
```

## 10. Update our servers and tell people

- **lumen** (the website itself, x86_64): install the new binary as `/opt/photon/photon`, keep the
  old one as `photon.prev-OLD`, restart the service, then load both sites. Never build there.
  Before the swap, run `sudo -u photon /opt/photon/photon.new check --config
  /etc/photon/http-config.json`. Move the new file into place with `mv`: the running binary can't
  be overwritten. If a site doesn't answer `200`, put the old one back and restart.
- **yoyo and haley** belong to the Homelab agent. Message it before any binary swap.
  `/opt`-style installs lose the port-443 capability when the binary is replaced
  (`scripts/linux/deploy.sh`); the `.deb` on haley doesn't.
- Tell projects that use Photon as a library (Belfry, PhotonMail) the version to pin and any API
  change.
- Keep `.claude/worktrees/release-$V` until the next release, for its Linux SDK cache. Before you
  remove an older one, look at `git -C .claude/worktrees/release-X status --short`: 0.1.0's held
  uncommitted source that existed nowhere else.

## If something goes wrong after publishing

| Problem | Do this |
|---|---|
| A file is missing or damaged | `gh release upload $V FILE --clobber`. If its contents changed, upload a new `SHA256SUMS` too and redo step 7, because the checksums changed |
| The release has a serious bug | Mark the last good one as latest, so the installer goes back to it: `gh release edit $PREV --latest`. In the tap, `git revert` the formula commit and push. Then fix it and release the next patch version |
| The formula fails | Fix `scripts/release/homebrew-formula.sh`, generate the formula again and push the tap. No new release needed |
| The website is broken | `git revert` the `Website/` change and run `scripts/deploy-website.sh` again |

Never delete a published release or its tag: installed formulae and scripts point at it.

## Not done yet

- **The macOS binary isn't notarized.** Installs through `curl`, the installer or Homebrew work. A
  browser download needs `xattr -d com.apple.quarantine photon`. Notarizing needs Brennan's
  Developer ID.
- Signed apt and dnf repositories (#0255); a container image, AUR and homebrew-core (#0256).
