// 构建前把 server/public/index.html 同步到本目录，保证 UI 与网页版一致
const fs = require('fs');
const path = require('path');
const src = path.join(__dirname, '..', 'server', 'public', 'index.html');
const destDir = path.join(__dirname, 'public');
fs.mkdirSync(destDir, { recursive: true });
fs.copyFileSync(src, path.join(destDir, 'index.html'));
console.log('[sync-ui] copied index.html ->', destDir);
