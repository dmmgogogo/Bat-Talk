"""按规格 1.5 独立生成转正挑战的测试向量，不参考 Go 输出。

用法：python gen_activate_vectors.py activate_vectors.json（需要 cryptography 包）
"""
import base64, hashlib, hmac, json, struct, sys
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric.x25519 import X25519PrivateKey
from cryptography.hazmat.primitives.kdf.hkdf import HKDF
u64 = lambda n: struct.pack('>Q', n)
s = lambda t: struct.pack('>H', len(t.encode())) + t.encode()
b64 = lambda b: base64.b64encode(b).decode()
pub = lambda k: k.public_key().public_bytes(serialization.Encoding.Raw, serialization.PublicFormat.Raw)
def vec(name, ident, server, uid, device, cid, nonce):
    i, e = X25519PrivateKey.from_private_bytes(ident), X25519PrivateKey.from_private_bytes(server)
    ip, ep = pub(i), pub(e)
    dh = i.exchange(e.public_key())
    assert dh == e.exchange(i.public_key())
    fp = hashlib.sha256(ip).hexdigest()[:16]
    info = s('BT-ACT-v1') + u64(uid) + s(device)
    k = HKDF(algorithm=hashes.SHA256(), length=32, salt=None, info=info).derive(dh)
    msg = s(cid) + ep + nonce + s(fp)
    return dict(name=name, uid=str(uid), device_id=device, challenge_id=cid, identity_priv=b64(ident), identity_pub=b64(ip),
                server_priv=b64(server), server_pub=b64(ep), nonce=b64(nonce), fingerprint=fp,
                dh_hex=dh.hex(), info_hex=info.hex(), key_hex=k.hex(), message_hex=msg.hex(),
                proof=b64(hmac.new(k, msg, hashlib.sha256).digest()))
r = lambda a: bytes(range(a, a + 32))
out = {
 'description': '转正挑战 proof 的测试向量（docs/multi-device-implementation.md 1.5），Go 和 Flutter 共用。整数大端；'
   '标签、device_id、challenge_id（传输用的十六进制串）、fingerprint 先写 2 字节长度；server_pub、nonce 直接拼接；HKDF 的 salt 为空，输出 32 字节。',
 'vectors': [
  vec('普通', r(0x00), r(0x40), 1001, '00112233445566778899aabbccddeeff', '0f1e2d3c4b5a69788796a5b4c3d2e1f0', r(0x80)),
  vec('uid 覆盖 8 个字节', r(0x20), r(0x60), 0x0102030405060708, 'ffeeddccbbaa99887766554433221100', 'a0a1a2a3a4a5a6a7a8a9aaabacadaeaf', r(0xC0)),
 ],
 'low_order_pubs': [b64(bytes(32)), b64(b'\x01' + bytes(31))],
}
json.dump(out, open(sys.argv[1], 'w'), ensure_ascii=False, indent=2)
open(sys.argv[1], 'a').write('\n')
