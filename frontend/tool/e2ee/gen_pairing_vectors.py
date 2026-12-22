"""按 docs/multi-device-implementation.md 6.2 到 6.4 独立生成扫码授权的测试向量，不参考 Dart 输出。

用法：python gen_pairing_vectors.py ../../test/e2ee/pairing_vectors.json
"""
import base64, hashlib, hmac, json, struct, sys
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric.x25519 import X25519PrivateKey, X25519PublicKey
from cryptography.hazmat.primitives.ciphers.aead import AESGCM
from cryptography.hazmat.primitives.kdf.hkdf import HKDF

u64 = lambda n: struct.pack('>Q', n)
s = lambda t: struct.pack('>H', len(t.encode())) + t.encode()
b64 = lambda b: base64.b64encode(b).decode()
raw_pub = lambda k: k.public_key().public_bytes(serialization.Encoding.Raw, serialization.PublicFormat.Raw)

ALPHABET = '0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ $%*+-./:'


def base45(data):  # RFC 9285
    out = ''
    for i in range(0, len(data), 2):
        chunk = data[i:i + 2]
        n = int.from_bytes(chunk, 'big')
        for _ in range(3 if len(chunk) == 2 else 2):
            out += ALPHABET[n % 45]
            n //= 45
    return out


UID = 0x0102030405060708  # 覆盖 8 字节大端的每一位
pairing_id = bytes(range(0xF0, 0x100))
n_priv, o_priv, id_priv = (bytes(range(a, a + 32)) for a in (0x10, 0x40, 0x70))
S = bytes(range(0xA0, 0xC0))
iv, nonce = bytes(range(0xC0, 0xCC)), bytes(range(0xD0, 0xE0))
n_key, o_key, id_key = map(X25519PrivateKey.from_private_bytes, (n_priv, o_priv, id_priv))
n_pub, o_pub, id_pub = map(raw_pub, (n_key, o_key, id_key))
fp = hashlib.sha256(id_pub).hexdigest()[:16]

qr = 'BTPAIR1:' + base45(bytes([1]) + u64(UID) + pairing_id + n_pub + S)
T = s('BT-PAIR-v1') + u64(UID) + pairing_id + n_pub + o_pub + s(fp)
dh = o_key.exchange(X25519PublicKey.from_public_bytes(n_pub))
K = HKDF(algorithm=hashes.SHA256(), length=64, salt=None, info=T).derive(dh + S)
k_enc, k_mac = K[:32], K[32:]
payload = {
    'v': 1, 'uid': UID, 'identity': {'priv': b64(id_priv), 'pub': b64(id_pub)},
    'group_keys': [{'gid': 7, 'kv': 1, 'key': b64(b'\x01' * 32)}, {'gid': 7, 'kv': 2, 'key': b64(b'\x02' * 32)}],
    'identity_records': {'9': {'current': b64(b'\x03' * 32), 'history': [], 'verified': True, 'gen': 1}},
    'owned_groups': [7],
    'ikr_version': 5, 'ikr_hash': 'ab' * 32,
}
ciphertext = iv + AESGCM(k_enc).encrypt(iv, json.dumps(payload, separators=(',', ':')).encode(), T)


def sas(n):
    mac = hmac.new(k_mac, s('BT-PAIR-SAS') + hashlib.sha256(ciphertext).digest() + n, hashlib.sha256).digest()
    return '%06d' % (int.from_bytes(mac[:4], 'big') % 1000000)


# 找一个以 0 开头的短码，覆盖补零
zero = next(n for n in (i.to_bytes(16, 'big') for i in range(10000)) if sas(n).startswith('0'))
confirm = hmac.new(k_mac, s('BT-PAIR-DONE') + T, hashlib.sha256).digest()
json.dump(dict(uid=UID, pairing_id=pairing_id.hex(), n_priv=b64(n_priv), n_pub=b64(n_pub), o_priv=b64(o_priv),
               o_pub=b64(o_pub), secret=b64(S), fp=fp, qr=qr, transcript=b64(T), k_enc=b64(k_enc), k_mac=b64(k_mac),
               payload=payload, ciphertext=b64(ciphertext), nonce=b64(nonce), sas=sas(nonce),
               zero_nonce=b64(zero), zero_sas=sas(zero), confirm=b64(confirm)),
          open(sys.argv[1], 'w'), indent=1)
