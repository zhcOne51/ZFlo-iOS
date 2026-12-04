const fs = require('fs')

// 通过 release 公开下载地址拿 ipa（API 资产接口在本机经常 fetch failed）
async function main() {
  const tag = process.argv[2] || 'build-47358126373'
  const url = `https://github.com/zhcOne51/ZFlo-iOS/releases/download/${tag}/ZFlo-unsigned.ipa`
  const out = process.argv[3] || ('D:/ZFlo-iOS/ZFlo-unsigned-' + Date.now() + '.ipa')
  console.log('downloading:', url)
  const h = { 'User-Agent': 'zflo-build' }
  if (process.env.GH_TOKEN) h.Authorization = 'Bearer ' + process.env.GH_TOKEN
  const res = await fetch(url, { headers: h, redirect: 'follow' })
  console.log('status:', res.status)
  if (res.status !== 200) {
    const text = await res.text()
    console.log('response:', text.slice(0, 200))
    process.exit(1)
  }
  const buf = Buffer.from(await res.arrayBuffer())
  fs.writeFileSync(out, buf)
  console.log('saved:', out, buf.length)
}

main().catch(e => { console.error('failed:', e.message); process.exit(1) })
