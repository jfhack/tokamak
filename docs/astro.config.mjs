// @ts-check
import { readdir, readFile, writeFile } from 'node:fs/promises';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { defineConfig } from 'astro/config';
import starlight from '@astrojs/starlight';
import mermaid from 'astro-mermaid';
import readmePages, { sidebarFrom } from './readme-pages.mjs';

const site = process.env.DOCS_SITE || 'http://localhost:4321';
const base = process.env.DOCS_BASE || '/';

const repo = process.env.DOCS_REPO;
const branch = process.env.DOCS_BRANCH || 'main';

// One page per README "## " section, in sidebar order. An unmapped section fails the build.
const groups = [
	{
		label: 'Getting started',
		items: [
			{
				slug: 'quick-start',
				section: 'Quick start',
				description: 'Bootstrap a host, build both images, and start your first chamber.',
			},
			{
				slug: 'starting-and-stopping',
				section: 'Starting and stopping',
				description: 'One command starts everything; stop, freeze and down are the three ways to end.',
			},
		],
	},
	{
		label: 'Using it',
		items: [
			{
				slug: 'more-than-one-chamber',
				section: 'More than one chamber',
				description:
					'Run several chamber VMs side by side, isolated by default, and let chosen ones talk through trunk groups.',
			},
			{
				slug: 'configuration',
				section: 'Configuration',
				description: 'Per-machine overrides in tokamak.conf, project disks, and the knobs that gate the port map.',
			},
			{
				slug: 'ports',
				section: 'Ports',
				description:
					'tokamak.ports: what may cross the boundary, in which direction, and why a vsock forward leaves the confinement intact.',
			},
			{
				slug: 'egress',
				section: 'Egress',
				description: 'The outbound ports that leave the duct uninspected, and how to change them.',
			},
			{
				slug: 'reading-the-record',
				section: 'Reading the record',
				description: 'DNS queries, refused connections and HTTPS requests, all kept on the gateway.',
			},
		],
	},
	{
		label: 'Security',
		items: [
			{
				slug: 'threat-model',
				section: 'Threat model',
				description: 'What tokamak defends against, in the order the risks actually matter.',
			},
			{
				slug: 'verification',
				section: 'Verification',
				description: 'What must fail and what must work from inside the chamber, and what check asserts.',
			},
			{ slug: 'known-gaps', section: 'Known gaps', description: 'What tokamak does not cover.' },
		],
	},
	{
		label: 'How it works',
		items: [
			{
				slug: 'topology',
				section: 'Topology',
				description:
					'The networks, the VMs and the channels between them, and why the chamber has no route to your LAN.',
			},
			{
				slug: 'design-notes',
				section: 'Design notes',
				description: 'The reasoning behind the main design choices.',
			},
			{
				slug: 'layout',
				section: 'Layout',
				title: 'Repository layout',
				description: 'Where everything lives in the repo.',
			},
		],
	},
	{
		items: [
			{
				slug: 'troubleshooting',
				section: 'Troubleshooting',
				description: 'Common failures and what to do about each.',
			},
		],
	},
];

// Starlight has no Pagefind exclude, so mark diagrams in the built HTML. Must precede starlight.
const searchSkipsDiagrams = {
	name: 'search-skips-diagrams',
	hooks: {
		'astro:build:done': async ({ dir }) => {
			const root = fileURLToPath(dir);
			for (const file of await readdir(root, { recursive: true })) {
				if (!file.endsWith('.html')) continue;
				const path = join(root, file);
				const html = await readFile(path, 'utf8');
				const marked = html.replaceAll(
					'<pre class="mermaid">',
					'<pre class="mermaid" data-pagefind-ignore>',
				);
				if (marked !== html) await writeFile(path, marked);
			}
		},
	},
};

export default defineConfig({
	site,
	base,
	publicDir: '../assets',
	vite: { server: { fs: { allow: ['.', '../assets'] } } },
	integrations: [
		readmePages({
			readme: '../README.md',
			groups,
			home: './src/home.mdx',
			out: './.pages',
			editBase: repo && `${repo}/edit/${branch}/`,
		}),
		// Must come before starlight, or mermaid fences render as code.
		mermaid({ autoTheme: true }),
		searchSkipsDiagrams,
		starlight({
			title: 'tokamak',
			description:
				'A libvirt/KVM confinement rig for running work you do not trust, on hosts where nested virtualisation is disabled.',
			logo: { src: '../assets/tokamak.svg' },
			favicon: '/favicon.svg',
			head: [
				{
					tag: 'link',
					attrs: { rel: 'icon', href: `${base.replace(/\/$/, '')}/favicon.ico`, sizes: '32x32' },
				},
			],
			social: repo ? [{ icon: 'github', label: 'Source', href: repo }] : [],
			sidebar: sidebarFrom(groups),
		}),
	],
});
