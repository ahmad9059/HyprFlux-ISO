# ISO hosting and releases (internal notes)

How HyprFlux ISOs are hosted and published, why it was set up this way, and what
is planned next. Written for maintainers. Last checked: 2026-12-24.

This repository is public: never put keys, tokens or account IDs in this file.

## Current state

| Item | Value |
|---|---|
| Release | v2.0.0 |
| File | `hyprflux-2026.12.22-x86_64.iso`, 4,711,866,368 bytes |
| SHA256 | `4f7c8f735ee211a0155670624baf205e2183c376a79a835de5aeffe0dee0ed27` |
| Public link | <https://www.hyprflux.dev/v2.0.0/hyprflux-2026.12.22-x86_64.iso> |
| HyprFlux revision on the ISO | `eb86b2f8829445b6f3fb1fa5124da1db57c12d56` |
| Mirror | <https://sourceforge.net/projects/hyprflux/files/v2.0.0/> |

## How a download works

```
www.hyprflux.dev/v2.0.0/<file>     Vercel: 307 redirect only, no ISO traffic
  -> dl.hyprflux.dev/v2.0.0/<file>   Cloudflare R2 custom domain
       -> bucket hyprflux-iso, object v2.0.0/<file>
```

- The redirect is in `vercel.json` in the HyprFluxDocs repository. It matches
  `/vX.Y.Z/hyprflux-*`, so a new version needs no change there.
- The bucket is in Western Europe (`weur`), because most SourceForge downloads
  came from Europe.
- Objects are stored with `Cache-Control: public, max-age=31536000, immutable`.
  Never replace a published file; use a new file name.
- Responses are not cached at the edge (`cf-cache-status: DYNAMIC`), so every
  download is read from R2.

## Domain and DNS

- Registrar: Spaceship. DNS: Cloudflare, Free plan. Website: Vercel.
- Nameservers: `frida.ns.cloudflare.com`, `newt.ns.cloudflare.com`.

| Type | Name | Content | Proxy |
|---|---|---|---|
| A | `hyprflux.dev` | `216.198.79.1` (Vercel) | DNS only |
| CNAME | `www` | `efa659860ff0005e.vercel-dns-017.com` (Vercel) | DNS only |
| TXT | `hyprflux.dev` | Google site verification | - |
| CNAME | `dl` | managed by the R2 custom domain | Proxied |

DNS moved from Spaceship to Cloudflare because an R2 custom domain needs its
zone in the same Cloudflare account on the Free plan.

**DNSSEC is off.** It was turned off for the move, because the old DS record
would have broken the domain. To turn it on again, enable it in Cloudflare, then
add the DS record that Cloudflare shows at Spaceship. Before any future
nameserver change, remove the DS record and wait for its TTL first.

**ECH is off** (`ech` zone setting). Cloudflare turns it on by default, but some
internet providers cut every connection that uses it. Firefox then shows
`PR_CONNECT_RESET_ERROR` instead of downloading, while curl still works. Leave it
off.

## Why this setup

| Option | Decision |
|---|---|
| Cloudflare R2 | Used. Downloads are free and it works with our own domain. |
| SourceForge | Mirror only. Slow, and browsers always get its download page first. |
| GitHub Releases | Notes and checksum only. Files are limited to 2 GiB. |
| Vercel | Redirect only. The free plan includes 100 GB a month, about 21 ISOs. |
| Google Drive, split files | Not used. |

Speed from the maintainer's connection (Pakistan, one 20-second sample each):
R2 1.6 MB/s, SourceForge 0.1 MB/s.

## Costs

Expected cost is $0 a month, apart from the yearly domain renewal.

- R2 includes 10 GB of storage, 1 million writes and 10 million reads a month.
  Download traffic is free.
- Extra storage costs about $0.015 per GB a month. R2 bills it; it does not stop
  at the free limit.
- The 10 GB is shared by every bucket in the Cloudflare account. The bucket keeps
  only the latest ISO, and holds two for the few minutes of an upload. The upload
  stops before changing anything if both would not fit in 9.8 GB.
- To go back to an earlier ISO: GitHub keeps the ISO of every run for 14 days as
  an artifact, and SourceForge has the main releases.
- Standard GitHub Actions runners are free for public repositories.

## Links

`https://www.hyprflux.dev/download/latest` always leads to the current ISO;
`/download/latest.sha256` and `/download/latest.json` describe it. They read
`latest.json` in the bucket through `api/download.js` in HyprFluxDocs. The site,
READMEs and release notes should use these, never a dated file name: dated links
stop working at the next refresh.

## Publishing a new version by hand

1. Build it with `bash scripts/build-container.sh`, then test the exact file
   (see `tests/README.md`).
2. Create the GitHub release, with the file name and SHA256 in its notes and the
   `.sha256` file attached. The refresh replaces both later.
3. Create an R2 key with object read and write access to the `hyprflux-iso`
   bucket only. Store it as the rclone remote `r2` in
   `~/.config/hyprflux/r2-rclone.conf`, mode 600:

   ```ini
   [r2]
   type = s3
   provider = Cloudflare
   access_key_id = <key ID>
   secret_access_key = <secret>
   endpoint = https://<account ID>.r2.cloudflarestorage.com
   region = auto
   no_check_bucket = true
   ```

4. Run `scripts/upload-r2.sh v2.1.0 out/build-<id>/hyprflux-<date>-x86_64.iso`.
   It uploads, downloads the public copy to check it, changes `latest.json`, and
   three minutes later deletes the ISO it replaces.
5. Upload it to SourceForge, and delete the R2 key.

## Verified for v2.0.0

- The website, the redirect and `dl.hyprflux.dev` respond correctly over HTTPS.
- The served file has the right size, and five 2 MB samples across it match the
  tested ISO. The whole file was not downloaded again for a full SHA256 check.
- The home page, download page, both READMEs and both releases use the new link.

Not tested: installation on real NVIDIA and AMD cards.

## Automatic refresh

`.github/workflows/refresh-iso.yml` runs after every push to `main`
that can change the ISO, and on the 1st, 11th and 21st at 02:17 UTC. Documentation
changes and commits with `[skip ci]` do not start it. It builds `main` with current Arch packages, tests it, and publishes it under the
version in `latest.json`. Only the date in the file name changes; a second ISO on the
same day is named `2026.12.25.2`. While one run publishes, only the newest waiting
run is kept.

| Job | What it does |
|---|---|
| build | Runs `build-iso.yml` |
| test | `tests/ci-vm-test.sh` for UEFI and BIOS: boot menu, offline installation, desktop after the reboot |
| publish | `scripts/upload-r2.sh`, then `scripts/update-release.sh` and `releases/latest.json` |

- A failed step leaves the published ISO in place, and GitHub sends an email.
- By hand: Actions, **Refresh ISO**, Run workflow. It publishes only when
  **publish** is selected.
- To pause it: Actions, **Refresh ISO**, Disable workflow.
- The R2 key is in the GitHub environment `r2`, which only `main` can use. To
  replace it, create a new key in Cloudflare, update `R2_ACCESS_KEY_ID` and
  `R2_SECRET_ACCESS_KEY` there, and delete "hyprflux-iso GitHub Actions". For a
  key made through the API, the secret is the SHA-256 of the token value.
- `main` reaches users without further review, so keep unfinished work on a
  branch.
- The virtual machine tests do not cover real graphics cards.
- GitHub disables schedules in public repositories after 60 days without
  activity. The commit that records each published ISO is meant to prevent that.
