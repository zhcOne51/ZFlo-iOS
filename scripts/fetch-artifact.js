const fs = require('fs')

// 下载 GitHub artifact（支持带 token 或不带尝试公开下载）
async function main() {
  const url = process.argv[2]
  const out = process.argv[3]
  if (!url || !out) { console.log('usage: node fetch-artifact.js <url> <out>'); process.exit(1) }
  const h = { 'User-Agent': 'zflo-build' }
  if (process.env.GH_TOKEN) h.Authorization = 'Bearer ' + process.env.GH_TOKEN
  const res = await fetch(url, { headers: h, redirect: 'follow' })
  console.log('status:', res.status)
  const buf = Buffer.from(await res.arrayBuffer())
  fs.writeFileSync(out, buf)
  console.log('saved:', out, buf.length, 'bytes')
  // 前 100 字节如果是 JSON 说明是错误信息
  const head = buf.slice(0, 100).toString('utf8')
  if (head.startsWith('{')) console.log('response:', head)
}

main().catch(e => { console.error('failed:', e.message); process.exit(1) })
