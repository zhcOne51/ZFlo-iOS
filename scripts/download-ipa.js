const fs = require('fs')

async function main() {
  const h = { Accept: 'application/vnd.github+json', 'User-Agent': 'zflo-build' }
  if (process.env.GH_TOKEN) h.Authorization = 'Bearer ' + process.env.GH_TOKEN
  const rel = await (await fetch('https://api.github.com/repos/zhcOne51/ZFlo-iOS/releases', { headers: h })).json()
  if (!Array.isArray(rel) || !rel.length) {
    console.log('no releases:', JSON.stringify(rel).slice(0, 300))
    return
  }
  // 取最新一条 release 的 ipa
  const asset = rel[0].assets.find(a => a.name.endsWith('.ipa')) || rel[0].assets[0]
  console.log('release:', rel[0].tag_name, 'asset:', asset.name, asset.size)
  const dl = await fetch('https://api.github.com/repos/zhcOne51/ZFlo-iOS/releases/assets/' + asset.id, {
    headers: { ...h, Accept: 'application/octet-stream' }
  })
  const buf = Buffer.from(await dl.arrayBuffer())
  const out = 'D:/ZFlo-iOS/ZFlo-unsigned-' + Date.now() + '.ipa'
  fs.writeFileSync(out, buf)
  console.log('saved:', out, buf.length)
}

main().catch(e => { console.error('failed:', e.message); process.exit(1) })
