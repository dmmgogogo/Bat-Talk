"""按规格独立生成 e2ee 测试向量，不参考 Dart 输出。"""
import base64, hashlib, json, struct, sys
from cryptography.hazmat.primitives import hashes
from cryptography.hazmat.primitives.ciphers.aead import AESGCM
from cryptography.hazmat.primitives.kdf.hkdf import HKDF

u32 = lambda n: struct.pack('>I', n)
u64 = lambda n: struct.pack('>Q', n)
lp = lambda b: struct.pack('>H', len(b)) + b
s = lambda t: lp(t.encode('utf-8'))
b64 = lambda b: base64.b64encode(b).decode()
compact = lambda o: json.dumps(o, separators=(',', ':'), ensure_ascii=False).encode()
env = lambda o: b64(compact(o))
fp = lambda k: hashlib.sha256(k).hexdigest()[:16]

def seal(key, info, aad, iv, pt):
    k = HKDF(algorithm=hashes.SHA256(), length=32, salt=None, info=info).derive(key)
    return AESGCM(k).encrypt(iv, pt, aad)

session = bytes(range(0x00, 0x20))
group = bytes(range(0x40, 0x60))
pubA = bytes(range(0x80, 0xA0))
pubB = bytes(range(0xC0, 0xE0))
mid = bytes(range(0x10, 0x20))
iv = bytes(range(0xA0, 0xAC))
A, B = 1001, 0x0102030405060708   # 大 uid 覆盖 8 字节大端的每一位
GID, KV, T = 70000, 3, 0x01020304
text = '你好，v3 🔐'
out = dict(session=b64(session), group=b64(group), pubA=b64(pubA), pubB=b64(pubB),
           fpA=fp(pubA), fpB=fp(pubB), mid=b64(mid), iv=b64(iv), A=A, B=B, gid=GID, kv=KV, t=T, text=text)

info = s('BT-MSG-v3') + u64(A) + u64(B)
aad = s('BT-MSG-v3') + u64(A) + u64(B) + u32(T) + mid + s(fp(pubA)) + s(fp(pubB))
out['private'] = dict(info=info.hex(), aad=aad.hex(), content=env({
    'v': 3, 'iv': b64(iv), 'ciphertext': b64(seal(session, info, aad, iv, text.encode())),
    'sfp': fp(pubA), 'rfp': fp(pubB), 'sid': A, 'rid': B, 't': T, 'mid': b64(mid)}))

info = s('BT-GRP-v3') + u64(GID) + u64(B) + u32(KV)
aad = s('BT-GRP-v3') + u64(GID) + u64(B) + u32(T) + mid + u32(KV)
out['groupMsg'] = dict(info=info.hex(), aad=aad.hex(), content=env({
    'v': 3, 'iv': b64(iv), 'ciphertext': b64(seal(group, info, aad, iv, text.encode())),
    'gid': GID, 'sid': B, 't': T, 'mid': b64(mid), 'kv': KV}))

info = s('BT-GKW-v3') + u64(A) + u64(B)
aad = s('BT-GKW-v3') + u64(GID) + u32(KV) + u64(A) + u64(B)
out['wrap'] = dict(info=info.hex(), aad=aad.hex(), content=env({
    'v': 3, 'iv': b64(iv), 'ciphertext': b64(seal(session, info, aad, iv, group))}))

CALL, TS = '00112233445566778899aabbccddeeff', 1_790_000_000_123
FA = ':'.join('%02X' % x for x in range(0x01, 0x21))
FB = ':'.join('%02X' % x for x in range(0xE0, 0x100))
# 会话级和媒体段重复同一条（大小写不同），去重后恰好一条
sdpA = f'v=0\r\na=fingerprint:SHA-256 {FB.lower()}\r\nm=audio 9 UDP/TLS/RTP/SAVPF 111\r\na=fingerprint:sha-256 {FB}\r\n'
sdpB = f'v=0\r\nm=audio 9 UDP/TLS/RTP/SAVPF 111\r\na=fingerprint:sha-256 {FA}\r\n'
RA, RB = bytes(range(0x20, 0x40)), bytes(range(0x30, 0x50))
def call(kind, frm, to, seq, payload):
    info = s('BT-CALL-v1') + u64(frm) + u64(to)
    aad = s('BT-CALL-v1') + s(CALL) + u64(frm) + u64(to) + s(kind) + u32(seq) + u64(TS)
    ct = seal(session, info, aad, iv, compact(payload))
    return ct, dict(info=info.hex(), aad=aad.hex(),
                    content=env({'v': 1, 'iv': b64(iv), 'ct': b64(ct), 'ts': TS, 'seq': seq}))
commit = hashlib.sha256(s('BT-CALL-COMMIT-v1') + s(CALL) + lp(RA)).digest()
oct_, out['offer'] = call('call_offer', A, B, 0, {'sdp': sdpA, 'sas_commit': b64(commit)})
h = hashlib.sha256(lp(iv) + u64(TS) + lp(oct_)).digest()
_, out['answer'] = call('call_answer', B, A, 0, {'sdp': sdpB, 'offer_sha256': b64(h), 'sas_random': b64(RB)})
# 视频通话：在末尾多一个字段
_, out['offerVideo'] = call('call_offer', A, B, 0, {'sdp': sdpA, 'sas_commit': b64(commit), 'media': 'video'})
_, out['answerVideo'] = call('call_answer', B, A, 0, {'sdp': sdpB, 'offer_sha256': b64(h), 'sas_random': b64(RB), 'video': True})
cand = 'candidate:1 1 udp 2122260223 192.0.2.1 50000 typ host'
_, out['ice'] = call('call_ice', A, B, 7, {'candidate': cand, 'sdpMid': '0', 'sdpMLineIndex': 0})
_, out['sas'] = call('call_sas', A, B, 0, {'sas_random': b64(RA)})
sas = hashlib.sha256(s('BT-CALL-SAS-v2') + lp(session) + s(CALL) + s('sha-256 ' + FB) + s('sha-256 ' + FA)
                     + lp(RA) + lp(RB)).digest()
out.update(callId=CALL, ts=TS, sdpA=sdpA, sdpB=sdpB, candidate=cand, offerHash=h.hex(), sasDigest=sas.hex(),
           rA=b64(RA), rB=b64(RB), commit=commit.hex(),
           sasIndexes=[int.from_bytes(sas[2*i:2*i+2], 'big') % 96 for i in range(6)])

def digits(uid, pub):
    d = hashlib.sha512(s('BT-SN-v1') + u64(uid) + pub).digest()
    for _ in range(5200):
        d = hashlib.sha512(lp(d) + lp(pub)).digest()
    return ''.join('%05d' % (int.from_bytes(d[i:i+5], 'big') % 100000) for i in range(0, 30, 5))
out['safetyNumber'] = digits(A, pubA) + digits(B, pubB)
out['safetyQr'] = 'BTSN1:' + b64(u64(A) + pubA + u64(B) + pubB)
json.dump(out, open(sys.argv[1], 'w'), ensure_ascii=False, indent=1)
