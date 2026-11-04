# tokamak docs

The web documentation, built from the repo's own `README.md`. There is no
second copy of the text: **edit the README** and the site follows. This
directory holds only what turns it into a site.

The site is [Starlight](https://starlight.astro.build) (Astro): Markdown in,
a static site with full-text search out. GitHub Pages serves the output.

Everything runs in Docker. Nothing is installed on the host, and nothing is
written back into the repo: the sources are mounted read-only, and the
generated pages and the build stay inside the container.

The container is kept as bare as the site allows, so that a hole in Node or
in a dependency gets little to work with. It runs as an unprivileged user
with no capabilities, on an image with no shell, no npm and no package
manager, so there is nothing to exec into. Its filesystem is read-only, the
code included; what a build writes goes to tmpfs and is gone with the
container. Dependencies install with their install scripts off.

## Preview

From this directory:

```sh
docker compose up dev        # http://127.0.0.1:4321  reloads as you edit the README
docker compose up preview    # http://127.0.0.1:4322  the built site, with search
```

`dev` has no search; Pagefind indexes the finished build, so use `preview`
to try it. Both bind to loopback only.

To check that it builds without serving it, with no network at all:

```sh
docker compose run --rm build
```

There is no shell to `docker compose exec` into. Node is there, at
`/nodejs/bin/node`, if a container needs looking at.

## How the README becomes pages

```
astro.config.mjs     the page map: which "## " section becomes which page,
                     in sidebar order, with its description
readme-pages.mjs     cuts the README into those pages before each build
src/home.mdx         the home page, the one page written here
../assets/           served as the site's public files: favicons, logo
```

Each `## ` section of the README is one page, and its `###` headings become
the page's own sections. The text above the first `## ` appears only on
GitHub, which is where the link to this site goes; the site's own home page
is `src/home.mdx`. The pages are written to `.pages/`, which only the
build reads.

**Adding a section to the README** needs one entry in the map in
`astro.config.mjs`, or the build stops and names it. Removing or renaming
one does the same, so no text is ever left off the site silently.

**Links in the README stay GitHub links**: `[Ports](#ports)`,
`[Troubleshooting](#troubleshooting)`. The build rewrites each to the page
that heading landed on, and fails on an anchor no heading has, so a link
that works on GitHub works on the site too.

Diagrams are code blocks tagged `mermaid`, rendered in the browser and kept
out of the search index.

## Publishing

`.github/workflows/docs.yml` builds and deploys on every push to `main` that
touches the README, `assets/` or `docs/`. A change to the workflow alone
waits for the next one, or for a manual run from the Actions tab ("docs",
then "Run workflow"). For it to deploy, the repository
needs one setting on GitHub: Settings > Pages > Build and deployment >
Source: "GitHub Actions".

The workflow passes the Pages URL and path in (`DOCS_SITE`, `DOCS_BASE`),
and the repo URL, which adds a GitHub link and an "Edit page" link that
opens the README on GitHub. Locally none of them are set
and the site serves from `/`.

## Dependencies

They are declared in `package.json`, locked in `package-lock.json`, and
installed into the `tokamak-docs` image. To change one, edit
`package.json`, then re-lock in a throwaway container, taking nothing
published in the last two weeks:

```sh
docker run --rm --user "$(id -u):$(id -g)" -e HOME=/tmp -v "$PWD:/w" -w /w node:24-slim \
  sh -c 'npm install --package-lock-only --before="$(date -d "14 days ago" +%F)"'
docker compose build
```

The `Dockerfile` installs on `node:24-slim` and runs on
`gcr.io/distroless/nodejs24-debian13:nonroot`, both pinned by digest. A
patched Node or Debian means bumping both, together, to digests that carry
the same Node version:

```sh
docker buildx imagetools inspect node:24-slim                                  # the Digest: line
docker buildx imagetools inspect gcr.io/distroless/nodejs24-debian13:nonroot
docker run --rm node:24-slim node -v
docker run --rm gcr.io/distroless/nodejs24-debian13:nonroot -v
```
