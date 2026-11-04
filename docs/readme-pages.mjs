// Cuts README.md into one page per "## " section, as mapped in astro.config.mjs.
// Fails the build rather than drop text or keep a dead link.
import { mkdir, readFile, readdir, rm, writeFile } from 'node:fs/promises';
import { join, relative, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

const isFence = (line) => line.trimStart().startsWith('```');

// GitHub's anchor algorithm, so README links work on the site too.
const anchor = (text) =>
	text
		.trim()
		.toLowerCase()
		.replace(/[^\p{L}\p{M}\p{N}\p{Pc} -]/gu, '')
		.replace(/ /g, '-');

/** Apply fn to every line outside a code fence; fenced lines pass through. */
function outsideFences(lines, fn) {
	let fenced = false;
	return lines.map((line) => {
		if (isFence(line)) {
			fenced = !fenced;
			return line;
		}
		return fenced ? line : fn(line);
	});
}

/** [{ heading, lines }] per "## " section; the text before the first has heading null. */
function splitSections(text) {
	const sections = [{ heading: null, lines: [] }];
	let fenced = false;
	for (const line of text.split('\n')) {
		if (isFence(line)) fenced = !fenced;
		if (!fenced && line.startsWith('## ')) sections.push({ heading: line.slice(3).trim(), lines: [] });
		else sections.at(-1).lines.push(line);
	}
	return sections;
}

function headingsIn(lines) {
	const found = [];
	outsideFences(lines, (line) => {
		if (/^#{2,6} /.test(line)) found.push(line.replace(/^#+ /, ''));
		return line;
	});
	return found;
}

function trim(lines) {
	const out = [...lines];
	while (out.length && out[0].trim() === '') out.shift();
	while (out.length && ['', '---'].includes(out.at(-1).trim())) out.pop();
	return out;
}

/**
 * @param {object} options
 * @param {string} options.readme      README path, relative to the docs root
 * @param {{ label?: string, items: { slug: string, section: string,
 *   title?: string, description?: string }[] }[]} options.groups  the page map
 * @param {string} options.home        the hand-written home page (.mdx)
 * @param {string} options.out         where the generated pages go
 * @param {string} [options.editBase]  e.g. https://github.com/<owner>/<repo>/edit/main/
 */
export default function readmePages({ readme, groups, home, out, editBase }) {
	const pages = groups.flatMap((g) => g.items);
	let root, repoRoot, sources;
	const repoPath = (path) => relative(repoRoot, path);

	async function generate() {
		const text = new Map();
		for (const path of sources) text.set(path, await readFile(path, 'utf8'));

		const sections = new Map(
			splitSections(text.get(resolve(root, readme)))
				.filter((s) => s.heading)
				.map((s) => [s.heading, s.lines]),
		);
		const unmapped = [...sections.keys()].filter((h) => !pages.some((p) => p.section === h));
		if (unmapped.length) throw new Error(`README sections with no page in astro.config.mjs: ${unmapped.join(', ')}`);

		const bodies = new Map();
		for (const p of pages) {
			const lines = sections.get(p.section);
			if (!lines) throw new Error(`astro.config.mjs maps "## ${p.section}", which the README no longer has`);
			bodies.set(p.slug, trim(outsideFences(lines, (l) => (l.startsWith('###') ? l.slice(1) : l))));
		}

		const anchors = new Map();
		for (const p of pages) {
			anchors.set(anchor(p.section), { slug: p.slug });
			for (const h of headingsIn(bodies.get(p.slug)))
				if (!anchors.has(anchor(h))) anchors.set(anchor(h), { slug: p.slug, hash: anchor(h) });
		}
		const self = repoPath(resolve(root, readme));

		// Relative links only: on GitHub Pages the site lives under /<repo>/.
		function rewrite(from, link, text, target) {
			if (/^[a-z]+:|^\/\//i.test(target)) return link;
			const [path, hash] = target.split('#');
			if (path && path !== self) return link;
			const dest = hash ? anchors.get(hash) : { slug: '' };
			if (!dest) throw new Error(`${from}: link to ${target}, but no heading has that anchor`);
			if (dest.slug === from) return `[${text}](${dest.hash ? `#${dest.hash}` : './'})`;
			const page = dest.slug ? `../${dest.slug}/` : '../';
			return `[${text}](${page}${dest.hash ? `#${dest.hash}` : ''})`;
		}

		const outDir = resolve(root, out);
		await mkdir(outDir, { recursive: true });
		const written = new Set();
		async function put(name, content) {
			written.add(name);
			const path = join(outDir, name);
			if ((await readFile(path, 'utf8').catch(() => null)) !== content) await writeFile(path, content);
		}

		for (const p of pages) {
			const body = outsideFences(bodies.get(p.slug), (line) =>
				line.replace(/\[([^\]]*)\]\(([^)\s]+)\)/g, (link, text, target) => rewrite(p.slug, link, text, target)),
			);
			const front = {
				title: p.title ?? p.section,
				description: p.description,
				editUrl: editBase && editBase + self,
			};
			const yaml = Object.entries(front)
				.filter(([, v]) => v)
				.map(([k, v]) => `${k}: ${JSON.stringify(v)}`)
				.join('\n');
			await put(`${p.slug}.md`, `---\n${yaml}\n---\n\n${body.join('\n')}\n`);
		}
		await put('index.mdx', text.get(resolve(root, home)));

		for (const name of await readdir(outDir)) if (!written.has(name)) await rm(join(outDir, name));
	}

	return {
		name: 'readme-pages',
		hooks: {
			'astro:config:setup': async ({ config, logger }) => {
				root = fileURLToPath(config.root);
				repoRoot = resolve(root, '..');
				sources = [resolve(root, readme), resolve(root, home)];
				await generate();
				logger.info(`${pages.length + 1} pages from ${sources.map(repoPath).join(', ')}`);
			},
			'astro:server:setup': ({ server, logger }) => {
				server.watcher.add(sources);
				server.watcher.on('change', async (file) => {
					if (!sources.includes(file)) return;
					try {
						await generate();
						logger.info(`pages regenerated: ${repoPath(file)} changed`);
					} catch (err) {
						logger.error(err.message);
					}
				});
			},
		},
	};
}

/** The Starlight sidebar for the same page map, so the order is written once. */
export const sidebarFrom = (groups) =>
	groups.flatMap((g) => (g.label ? [{ label: g.label, items: g.items.map((p) => p.slug) }] : g.items.map((p) => p.slug)));
