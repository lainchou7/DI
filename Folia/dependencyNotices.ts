// DI stage integration, 2026-12-28. Distributed under the Folia stage's AGPL-3.0 terms.
import { createHash } from 'node:crypto';
import { readdirSync, readFileSync } from 'node:fs';
import path from 'node:path';
import type { Plugin } from 'vite';

// These two npm tarballs identify their license but omit the text. Pin each substitute
// to the version and gitHead verified against npm and the corresponding source tree.
const supplements = new Map([
    ['@pixi/colord@2.9.6', {
        file: 'pixi-colord-2.9.6.txt',
        source: 'https://github.com/omgovich/colord/blob/5344fbf77b736f81cd33c21050021bc09bc9dd1d/LICENSE.md',
        hash: '7613d4594ee8b6163926af3435dae61c9e3d5a27cd137bd76a543ba40002d8fc',
    }],
    ['@react-three/fiber@9.8.1', {
        file: 'react-three-fiber-9.8.1.txt',
        source: 'https://github.com/pmndrs/react-three-fiber/blob/53ec672ac4a7189711766b87ece18889abbb32d4/LICENSE',
        hash: '9c35b5de7b7493a707fffe4eb23bd2f7f449153c1911f7c6eefb4e591fd5349a',
    }],
]);

export function createStageNotices(root: string) {
    // Vite builds dedicated workers separately. All hooks in this build share one index.
    const packages = new Map<string, Set<string>>();
    const collect = (kind: 'worker' | 'page'): Plugin => ({
        name: `di-stage-notices-${kind}`,
        apply: 'build',
        generateBundle(_, bundle) {
            for (const chunk of Object.values(bundle)) {
                if (chunk.type !== 'chunk') continue;
                for (const id of chunk.moduleIds) {
                    const clean = id.split('?')[0].replaceAll('\\', '/');
                    if (!clean.includes('/node_modules/') || clean.startsWith('\0')) continue;
                    const parts = clean.split('/node_modules/');
                    const leaf = parts.pop()!.split('/');
                    const name = leaf.slice(0, leaf[0].startsWith('@') ? 2 : 1).join('/');
                    const dir = path.join(parts.join('/node_modules/'), 'node_modules', name);
                    const key = path.relative(root, dir).split(path.sep).join('/');
                    if (!key.startsWith('node_modules/')) this.error(`Unexpected dependency location for ${name}`);
                    const uses = packages.get(key) ?? new Set<string>();
                    uses.add(kind);
                    packages.set(key, uses);
                }
            }
            if (kind === 'worker') return;

            // src/index.css imports Tailwind through PostCSS, outside the JS module graph.
            packages.set('node_modules/tailwindcss', new Set(['styles']));
            const locked = JSON.parse(readFileSync(path.join(root, 'package-lock.json'), 'utf8')).packages;
            const sections = ['# DI stage dependency licenses\n'];
            const index = [];
            for (const key of [...packages.keys()].sort()) {
                const dir = path.join(root, key);
                const { name, version, license } = JSON.parse(readFileSync(path.join(dir, 'package.json'), 'utf8'));
                const spec = `${name}@${version}`;
                // Some npm lock entries omit the optional SPDX field. Require a matching
                // installed version and package license, and check any declared lock license.
                const entry = locked[key];
                if (!entry?.integrity || entry.version !== version || !license ||
                    (entry.license !== undefined && entry.license !== license)) {
                    this.error(`Verify the lockfile and license of ${spec}`);
                }
                const files = readdirSync(dir, { withFileTypes: true }).filter(file => file.isFile())
                    .map(file => file.name).filter(file => /^(?:licen[sc]e|copying|copyright|notice|third[-_ ]party[-_ ](?:notices?|licenses?))(?:[.\-_]|$)/i.test(file)).sort();
                const usedBy = [...packages.get(key)!].sort();
                sections.push(`## ${name} - ${version} (${license})\n`);
                const extra = supplements.get(spec);
                if (extra) {
                    const text = readFileSync(path.join(root, 'di-stage/licenses', extra.file), 'utf8');
                    if (createHash('sha256').update(text).digest('hex') !== extra.hash) this.error(`Check ${spec} license text`);
                    sections.push(`[Original license](${extra.source})\n\n${text}`);
                } else if (!files.some(file => /^(licen[sc]e|copying)/i.test(file))) {
                    this.error(`Missing license text for ${spec}`);
                }
                for (const file of files) {
                    const text = readFileSync(path.join(dir, file), 'utf8');
                    if (!text.trim()) this.error(`Empty ${file} for ${spec}`);
                    sections.push(`### ${file}\n\n${text}`);
                }
                index.push({ name, version, license, usedBy, files, supplement: extra?.source });
            }
            // These two imports anchor the page and lyric parser worker respectively.
            if (!index.some(row => row.name === 'react' && row.usedBy.includes('page')) ||
                !index.some(row => row.name === '@applemusic-like-lyrics/ttml' && row.usedBy.includes('worker'))) {
                this.error('Incomplete page or lyric worker license inventory');
            }
            this.emitFile({ type: 'asset', fileName: 'licenses/npm-dependencies.md', source: sections.join('\n') + '\n' });
            this.emitFile({ type: 'asset', fileName: 'licenses/npm-index.json', source: JSON.stringify(index, null, 2) + '\n' });
        },
    });
    return { page: collect('page'), workers: () => [collect('worker')] };
}
