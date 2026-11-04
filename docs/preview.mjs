// `astro build && astro preview`, for an image with no shell to chain them.
import { build, preview } from 'astro';

await build({});
await preview({ server: { host: '0.0.0.0' } });
