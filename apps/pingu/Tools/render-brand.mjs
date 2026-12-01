//   SHARP_FROM=<dir with node_modules/sharp> node Tools/render-brand.mjs Brand/pingu-source.png
// Then copy the PNGs into Brand/ and the asset catalogues, and make the TEST icons with
// test-icon.swift on a Mac.
import { createRequire } from 'module';
import fs from 'fs';
const sharp = createRequire(`${process.env.SHARP_FROM ?? process.cwd()}/package.json`)('sharp');

const src = await sharp(process.argv[2]).resize(1024, 1024).removeAlpha().png().toBuffer();
const b64 = src.toString('base64');
await sharp(src).png().toFile('AppIcon-1024.png');

// macOS: 824 px squircle centred, transparent margin, soft drop shadow.
const mac = `<svg xmlns="http://www.w3.org/2000/svg" width="1024" height="1024"><defs><clipPath id="sq"><rect x="100" y="100" width="824" height="824" rx="185"/></clipPath>
<filter id="sh" x="-20%" y="-20%" width="140%" height="140%"><feGaussianBlur stdDeviation="14"/></filter></defs>
<rect x="100" y="112" width="824" height="824" rx="185" fill="#000" opacity=".3" filter="url(#sh)"/>
<image href="data:image/png;base64,${b64}" x="100" y="100" width="824" height="824" clip-path="url(#sq)"/></svg>`;
await sharp(Buffer.from(mac)).png().toFile('AppIcon-mac-1024.png');
for (const n of [16, 32, 64, 128, 256, 512, 1024]) await sharp('AppIcon-mac-1024.png').resize(n, n).png().toFile(`icon_${n}.png`);

// Avatar mark: the icon in a circle.
const mark = `<svg xmlns="http://www.w3.org/2000/svg" width="512" height="512"><defs><clipPath id="c"><circle cx="256" cy="256" r="256"/></clipPath></defs>
<image href="data:image/png;base64,${b64}" width="512" height="512" clip-path="url(#c)"/></svg>`;
await sharp(Buffer.from(mark)).png().toFile('pingu-mark.png');

// Menu bar template: black head with the face cut out (widow's peak), slanted pill eyes, beak dot.
const glyph = `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 36 36" width="36" height="36">
<defs><clipPath id="in"><circle cx="18" cy="19" r="14.6"/></clipPath>
<mask id="m"><rect width="36" height="36" fill="#fff"/><g clip-path="url(#in)" fill="#000">
<circle cx="12.6" cy="21.5" r="8.2"/><circle cx="23.4" cy="21.5" r="8.2"/><ellipse cx="18" cy="28" rx="13" ry="8"/></g></mask></defs>
<circle cx="18" cy="19" r="16.5" fill="#000" mask="url(#m)"/>
<rect x="11.6" y="17.2" width="3.6" height="7.6" rx="1.8" transform="rotate(-30 13.4 21)"/>
<rect x="20.6" y="16.2" width="3.6" height="7.6" rx="1.8" transform="rotate(-30 22.4 20)"/>
<ellipse cx="19.6" cy="25.4" rx="1.7" ry="1.2"/>
</svg>`;
fs.writeFileSync('MenuBarTemplate.svg', glyph);
await sharp(Buffer.from(glyph), { density: 72 }).png().toFile('MenuBarTemplate@2x.png');
await sharp(Buffer.from(glyph), { density: 36 }).png().toFile('MenuBarTemplate.png');
