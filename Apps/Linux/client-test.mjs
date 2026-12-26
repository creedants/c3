// Independent client using the same handshake as C3's browser.
import assert from 'node:assert/strict'
import { once } from 'node:events'
import { createRequire } from 'node:module'
import { device, rememberedDevice } from '../../browser/protocol.js'
const WebSocket = createRequire(new URL('../../browser/package.json', import.meta.url))('ws')
let input = ''
for await (const chunk of process.stdin) input += chunk
const connect = device(new URL(input).searchParams)
const saved = rememberedDevice(await connect.credential())
for (const start of [connect, saved]) {
  const ws = new WebSocket('ws://127.0.0.1:' + process.argv[2])
  ws.on('ping', () => assert.fail('Unexpected WebSocket control ping'))
  await once(ws, 'open')
  const handshake = start()
  const receive = async () => JSON.parse((await once(ws, 'message'))[0])
  ws.send(JSON.stringify(handshake.hello))
  const { auth, session } = await handshake.authenticate((await receive()).challenge._0)
  ws.send(JSON.stringify(auth))
  const read = async () => session.open(await receive())
  assert.equal((await read()).hostInfo._0.hostName, 'Home')
  const ping = JSON.stringify(session.seal({input:{_0:{ping:{sentAt:123}}}}))
  ws.send(ping)
  assert.equal((await read()).hostEvent._0.pong.sentAt, 123)
  if (start === connect) {
    ws.send(JSON.stringify(session.seal({startGlance:{_0:{codec:'h264',maxFramesPerSecond:30,
      maxLongEdge:1600, jpegQuality:0.5, window:1}}})))
    const video = (await read()).video._0
    assert.ok(video.keyframe && video.parameterSets.length === 2)
    ws.send(JSON.stringify(session.seal({input:{_0:{pointerMove:{x:0.4,y:0.5}}}})))
    ws.send(JSON.stringify(session.seal({requestKeyframe:{}})))
    ws.send(JSON.stringify(session.seal({frameAck:{}})))
    assert.ok((await read()).video._0.keyframe)
    // Hold frame credit while checking application heartbeats across two
    // former ten-second keepalive boundaries. ACK before the 12s deadline.
    if (process.env.C3_SOAK) {
      for (let i = 0; i < 12; i++) {
        await new Promise(resolve => setTimeout(resolve, 2000))
        ws.send(JSON.stringify(session.seal({input:{_0:{ping:{sentAt:i}}}})))
        assert.equal((await read()).hostEvent._0.pong.sentAt, i)
        ws.send(JSON.stringify(session.seal({frameAck:{}})))
        assert.ok((await read()).video._0.data)
      }
    }
    ws.send(JSON.stringify(session.seal({bye:{}})))
  } else {
    ws.send(ping) // Replaying the exact packet must close the connection.
  }
  await once(ws, 'close')
}
