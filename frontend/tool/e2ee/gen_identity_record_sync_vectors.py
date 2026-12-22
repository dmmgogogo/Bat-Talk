"""按 docs/multi-device-implementation.md 5.2 独立生成公钥记录同步的测试向量，不参考 Dart 输出。

用法：python gen_identity_record_sync_vectors.py ../../test/e2ee/identity_record_sync_vectors.json
"""
import base64, hashlib, json, struct, sys
from cryptography.hazmat.primitives import hashes
from cryptography.hazmat.primitives.ciphers.aead import AESGCM
from cryptography.hazmat.primitives.kdf.hkdf import HKDF

u64 = lambda n: struct.pack('>Q', n)
s = lambda t: struct.pack('>H', len(t.encode())) + t.encode()
b64 = lambda b: base64.b64encode(b).decode()
compact = lambda o: json.dumps(o, separators=(',', ':'), ensure_ascii=False).encode()

UID, VERSION = 0x0102030405060708, 0x1112131415161718  # 覆盖 8 字节大端的每一位
priv = bytes(range(0x00, 0x20))
FP = hashlib.sha256(bytes(range(0x80, 0xA0))).hexdigest()[:16]
iv = bytes(range(0xA0, 0xAC))
k1, k2, k3 = (bytes([n]) * 32 for n in (1, 2, 3))
contacts = {
    '7': {'current': b64(k1), 'history': [], 'verified': False, 'gen': 0},
    '1002': {'current': b64(k3), 'history': [b64(k1), b64(k2)], 'verified': True, 'gen': 2},
}
owned = [5, 70000]
key = HKDF(algorithm=hashes.SHA256(), length=32, salt=None, info=s('BT-IKR-v1') + u64(UID)).derive(priv)
aad = s('BT-IKR-v1') + u64(UID) + u64(VERSION) + s(FP)
raw = compact({'v': 1, 'iv': b64(iv), 'ct': b64(AESGCM(key).encrypt(iv, compact({'contacts': contacts, 'owned_groups': owned}), aad))})
json.dump(dict(uid=UID, version=VERSION, priv=b64(priv), fp=FP, iv=b64(iv), contacts=contacts, owned_groups=owned,
               blob=b64(raw), hash=hashlib.sha256(raw).hexdigest()),
          open(sys.argv[1], 'w'), ensure_ascii=False, indent=1)
