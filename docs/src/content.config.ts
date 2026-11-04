import { defineCollection } from 'astro:content';
import { glob } from 'astro/loaders';
import { docsSchema } from '@astrojs/starlight/schema';

// Starlight's docsLoader, pointed at the generated pages.
export const collections = {
	docs: defineCollection({
		loader: glob({ base: './.pages', pattern: '**/[^_]*.{md,mdx}' }),
		schema: docsSchema(),
	}),
};
