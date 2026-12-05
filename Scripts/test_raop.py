#!/usr/bin/env python3
"""Faux émetteur AirPlay 1 pour tester SonosRelay sans iPhone.

Joue ~3 s d'un la 440 Hz : défi Apple-Challenge (vérifié), clé AES chiffrée RSA-OAEP, paquets ALAC
« non compressés » chiffrés AES-CBC, envoyés en UDP. Nécessite openssl.
Usage : python3 Scripts/test_raop.py [hôte] [port]
"""
import base64, math, os, re, socket, struct, subprocess, sys, tempfile, time

HOST = sys.argv[1] if len(sys.argv) > 1 else "127.0.0.1"
PORT = int(sys.argv[2]) if len(sys.argv) > 2 else 7100
ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

src = open(os.path.join(ROOT, "SonosRelay/Engine/RAOPKey.swift")).read()
b64 = re.search(r'privateKeyBase64 = "([^"]+)"', src).group(1)
tmp = tempfile.mkdtemp()
pem = os.path.join(tmp, "key.pem"); pub = os.path.join(tmp, "pub.pem")
open(pem, "w").write("-----BEGIN RSA PRIVATE KEY-----\n" + "\n".join(b64[i:i+64] for i in range(0, len(b64), 64)) + "\n-----END RSA PRIVATE KEY-----\n")
subprocess.run(["openssl", "rsa", "-in", pem, "-pubout", "-out", pub], check=True, capture_output=True)

def openssl(*args, data=b""):
    return subprocess.run(["openssl", *args], input=data, check=True, capture_output=True).stdout

sock = socket.create_connection((HOST, PORT), timeout=5)
cseq = 0
def rtsp(method, headers=None, body=b"", uri="rtsp://127.0.0.1/1"):
    global cseq
    cseq += 1
    h = {"CSeq": cseq, "User-Agent": "TestRAOP/1.0", **(headers or {})}
    if body: h["Content-Length"] = len(body)
    sock.sendall((f"{method} {uri} RTSP/1.0\r\n" + "".join(f"{k}: {v}\r\n" for k, v in h.items()) + "\r\n").encode() + body)
    buf = b""
    while b"\r\n\r\n" not in buf: buf += sock.recv(4096)
    head, _, rest = buf.partition(b"\r\n\r\n")
    lines = head.decode().split("\r\n")
    hdrs = {l.split(":", 1)[0].lower(): l.split(":", 1)[1].strip() for l in lines[1:] if ":" in l}
    n = int(hdrs.get("content-length", 0))
    while len(rest) < n: rest += sock.recv(4096)
    print(method, "->", lines[0]); return lines[0], hdrs

# 1. OPTIONS + défi
challenge = os.urandom(16)
status, h = rtsp("OPTIONS", {"Apple-Challenge": base64.b64encode(challenge).decode().rstrip("=")})
assert "200" in status
resp = h["apple-response"]; resp += "=" * (-len(resp) % 4)
plain = openssl("pkeyutl", "-verifyrecover", "-pubin", "-inkey", pub, data=base64.b64decode(resp))
local_ip = socket.inet_aton(sock.getsockname()[0]) if ":" not in sock.getsockname()[0] else socket.inet_pton(socket.AF_INET6, sock.getsockname()[0])
print("défi Apple-Response : début =", plain[:16] == challenge, "| adresse =", plain[16:16+len(local_ip)] == local_ip)
assert plain[:16] == challenge

# 2. ANNOUNCE (clé AES + ALAC)
key, iv = os.urandom(16), os.urandom(16)
enc = openssl("pkeyutl", "-encrypt", "-pubin", "-inkey", pub, "-pkeyopt", "rsa_padding_mode:oaep", data=key)
sdp = ("v=0\r\no=iTunes 1 0 IN IP4 127.0.0.1\r\ns=iTunes\r\nc=IN IP4 127.0.0.1\r\nt=0 0\r\nm=audio 0 RTP/AVP 96\r\n"
       "a=rtpmap:96 AppleLossless\r\na=fmtp:96 352 0 16 40 10 14 2 255 0 0 44100\r\n"
       f"a=rsaaeskey:{base64.b64encode(enc).decode().rstrip('=')}\r\na=aesiv:{base64.b64encode(iv).decode().rstrip('=')}\r\n").encode()
status, _ = rtsp("ANNOUNCE", {"Content-Type": "application/sdp"}, sdp); assert "200" in status

# 3. SETUP
usock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); usock.bind(("0.0.0.0", 0))
csock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); csock.bind(("0.0.0.0", 0))
status, h = rtsp("SETUP", {"Transport": f"RTP/AVP/UDP;unicast;interleaved=0-1;mode=record;control_port={csock.getsockname()[1]};timing_port=6002"})
assert "200" in status
server_port = int(re.search(r"server_port=(\d+)", h["transport"]).group(1))
server_ctl = int(re.search(r"control_port=(\d+)", h["transport"]).group(1))
print("server_port", server_port, "control_port", server_ctl)

# 4. RECORD, volume, métadonnées
status, _ = rtsp("RECORD", {"Range": "npt=0-", "RTP-Info": "seq=1;rtptime=0"}); assert "200" in status
rtsp("SET_PARAMETER", {"Content-Type": "text/parameters"}, b"volume: -10.000000\r\n")
def dmap(tag, val): return tag.encode() + struct.pack(">I", len(val)) + val
items = dmap("minm", "La 440".encode()) + dmap("asar", "Test RAOP".encode()) + dmap("asal", "Essai".encode())
rtsp("SET_PARAMETER", {"Content-Type": "application/x-dmap-tagged"}, dmap("mlit", items))

# 5. Audio : trames ALAC non compressées (échappement), chiffrées AES-CBC
class Bits:
    def __init__(s): s.v = 0; s.n = 0
    def put(s, val, bits): s.v = (s.v << bits) | (val & ((1 << bits) - 1)); s.n += bits
    def bytes(s):
        pad = -s.n % 8; return (s.v << pad).to_bytes((s.n + pad) // 8, "big")
def alac_frame(samples):
    b = Bits(); b.put(1, 3); b.put(0, 4); b.put(0, 12); b.put(0, 1); b.put(0, 2); b.put(1, 1)
    for l, r in samples: b.put(l, 16); b.put(r, 16)
    b.put(7, 3); return b.bytes()
def encrypt(data):
    n = len(data) & ~15
    return openssl("enc", "-aes-128-cbc", "-nopad", "-K", key.hex(), "-iv", iv.hex(), data=data[:n]) + data[n:] if n else data

seq, ts, ssrc, t0 = 1, 0, 0x1234ABCD, 0
frames = int(3 * 44100 / 352)
dropped = {40}  # on « perd » un paquet pour tester la retransmission
retr = []
for i in range(frames):
    samples = []
    for k in range(352):
        v = int(12000 * math.sin(2 * math.pi * 440 * (i * 352 + k) / 44100)); samples.append((v, v))
    pkt = struct.pack(">BBHII", 0x80, 0xE0 if i == 0 else 0x60, seq & 0xFFFF, ts, ssrc) + encrypt(alac_frame(samples))
    if i in dropped:
        retr.append((seq, pkt))
    else:
        usock.sendto(pkt, (HOST, server_port))
    if retr and i == 45:  # le serveur a dû demander le paquet 40 sur notre port de contrôle
        csock.settimeout(1)
        try:
            req, _ = csock.recvfrom(64)
            print("demande de retransmission :", req.hex(), "→ seq", struct.unpack(">H", req[4:6])[0])
            s, p = retr.pop()
            csock.sendto(b"\x80\xd6" + struct.pack(">H", 1) + p, (HOST, server_ctl))
        except socket.timeout:
            print("pas de demande de retransmission reçue")
    seq += 1; ts += 352
    time.sleep(352 / 44100 * 0.5)  # 2x temps réel
time.sleep(1)
rtsp("TEARDOWN")
print("OK")
