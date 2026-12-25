"""Use only a loopback TCP peer. No camera, outside service, or photo library is used."""
import argparse
import pathlib
import socket
import struct
import subprocess
import tempfile
import threading
import time

MiB = 1024 * 1024
block = bytes((i ^ (i >> 3) ^ (i >> 7)) & 255 for i in range(65521))
def pack(fmt, *values):
    return struct.pack("<" + fmt, *values)
def packet(kind, body=b""):
    return pack("II", len(body) + 8, kind) + body
def readn(conn, n):
    data = bytearray()
    while len(data) < n:
        part = conn.recv(n - len(data))
        if not part:
            raise EOFError
        data.extend(part)
    return data
def read_packet(conn):
    size, kind = struct.unpack("<II", readn(conn, 8))
    assert 8 <= size <= 1024
    return kind, readn(conn, size - 8)
def catalog(size):
    path = b"/DCIM/100MSDCF/DSC00123.ARW"
    root = bytes(140) + pack("II", 1, 1)
    item = pack("II", 1, 1123) + bytes(20) + pack("Q", 1750000000000) + bytes(40) + pack("I", 1)
    file = pack("II", 1, len(path)) + path + pack("IQ", 0xB101, size) + bytes(44)
    return root + item + file
def status(tx, code=0x2001):
    return packet(7, pack("HI", code, tx))
def data_start(tx, count):
    return packet(9, pack("IQ", tx, count))
def frame(tx, payload, final=True):
    return packet(12 if final else 10, pack("I", tx) + payload)
def send_data(conn, tx, data):
    conn.sendall(data_start(tx, len(data)) + frame(tx, data) + status(tx))

def serve(listener, scenario, data, requests, failures, rate):
    try:
        with listener.accept()[0] as cmd, listener.accept()[0] as evt:
            cmd.settimeout(26 if scenario == "timeout" else 8)
            evt.settimeout(8)
            cmd.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
            assert read_packet(cmd)[0] == 1
            hello = packet(2, pack("I", 42) + bytes(22))
            for part in (hello[:3], hello[3:9], hello[9:]):
                cmd.sendall(part)
            assert read_packet(evt)[0] == 3
            evt.sendall(packet(4))
            while True:
                kind, body = read_packet(cmd)
                if kind == 14:
                    continue
                assert kind == 6
                op, tx = struct.unpack_from("<HI", body, 4)
                if op == 0x1001:
                    send_data(cmd, tx, bytes(11) + pack("IH", 1, 0x923C) + bytes(20))
                elif op == 0x9202:
                    send_data(cmd, tx, pack("H", 300))
                elif op in (0x9210, 0x9201):
                    cmd.sendall(status(tx))
                elif op == 0x923C:
                    slot, = struct.unpack_from("<I", body, 22)
                    if slot == 1:
                        send_data(cmd, tx, catalog(len(data)))
                    else:
                        cmd.sendall(status(tx, 0x2013))
                elif op == 0x923D:
                    content, high, lo, hi, count = struct.unpack_from("<IIIII", body, 10)
                    assert (content, high) == (1123, (1 << 24) | 1)
                    offset = lo + (hi << 32)
                    assert 0 < count <= 8 * MiB and offset + count <= len(data)
                    requests.append((offset, count))
                    if scenario == "alwaysBusy":
                        cmd.sendall(status(tx, 0x2019))
                        continue
                    if scenario == "reject":
                        cmd.sendall(status(tx, 0x2009))
                        continue
                    if len(requests) == 1 and scenario in ("busy", "fallback", "tail", "parameter"):
                        code = {"busy": 0x2019, "parameter": 0x2006}.get(scenario, 0x201D)
                        cmd.sendall(status(tx, code))
                        continue
                    if scenario == "shortRange":
                        count = min(count, 3 * MiB)
                    if scenario == "overrun":
                        cmd.sendall(data_start(tx, count + 1))
                        continue
                    if scenario == "unknownOverrun":
                        cmd.sendall(data_start(tx, 2**64-1) + pack("III", 13 + count, 12, tx))
                        continue
                    if scenario == "badResponse":
                        cmd.sendall(data_start(tx, 20) + frame(tx, data[:20]) + status(tx + 1))
                        continue
                    if scenario == "noData":
                        cmd.sendall(status(tx))
                        continue
                    if scenario == "invalidFrame":
                        cmd.sendall(data_start(tx, count) + pack("II", 10, 10) + bytes(2))
                        continue
                    if scenario == "tooMuchData":
                        cmd.sendall(data_start(tx, 127) + frame(tx, data[:128]))
                        continue
                    payload = data[offset:offset+count]
                    if scenario == "probe":
                        cmd.sendall(packet(13))
                        assert read_packet(cmd)[0] == 14
                    if scenario == "badTx":
                        cmd.sendall(data_start(tx, count) + frame(tx + 1, payload[:150]))
                        continue
                    if scenario == "badEnd":
                        cmd.sendall(data_start(tx, count) + frame(tx, payload, False) + status(tx))
                        continue
                    if scenario == "busyPartial":
                        cmd.sendall(data_start(tx, 100) + frame(tx, payload[:100]) + status(tx, 0x2019))
                        continue
                    if scenario == "short":
                        cmd.sendall(data_start(tx, count) + frame(tx, payload[:300]) + status(tx))
                        continue
                    if scenario == "split":
                        # Break the packet length, type, tx, payload and response across TCP writes.
                        wire = data_start(tx, count) + frame(tx, payload[:29], False) + frame(tx, payload[29:]) + status(tx)
                        for i in range(0, len(wire), 3):
                            cmd.sendall(wire[i:i+3])
                            time.sleep(0.0004)
                        continue
                    cmd.sendall(data_start(tx, 2**64-1 if scenario == "unknown" else count))
                    if scenario in ("cancel", "eof", "timeout"):
                        cmd.sendall(pack("III", count + 12, 12, tx) + payload[:16384])
                        if scenario == "eof":
                            return
                        read_packet(cmd)
                        raise AssertionError("interrupted read did not close")
                    # "model" matches the number of historical payload reads, not an
                    # assertion that the camera uses this exact PTP packet size.
                    width = {"framed": 16384, "model": 2*MiB - 12}.get(scenario, count)
                    speed = rate or (12 if scenario == "paced" else 0)
                    t0 = time.monotonic()
                    for pos in range(0, count, width):
                        end = min(pos + width, count)
                        if scenario == "framed" and not speed:
                            cmd.sendall(frame(tx, payload[pos:end], end == count))
                            continue
                        cmd.sendall(pack("III", end - pos + 12, 12 if end == count else 10, tx))
                        for part in range(pos, end, 16384):
                            stop = min(part + 16384, end)
                            if speed:
                                wait = t0 + stop / (speed * 1_000_000) - time.monotonic()
                                if wait > 0:
                                    time.sleep(wait)
                            cmd.sendall(payload[part:stop])
                    cmd.sendall(status(tx))
                else:
                    raise AssertionError(hex(op))
    except (EOFError, BrokenPipeError, ConnectionResetError):
        pass
    except BaseException as exc:
        failures.append(exc)

def check(binary, scenario, mode, size, rate=0):
    length = {"small": 127, "split": 237, "tail": 5*MiB+1, "paced": 9*MiB+371}.get(scenario, size)
    data = (block * (length // len(block) + 1))[:length]
    requests, failures = [], []
    with tempfile.TemporaryDirectory() as tmp, socket.socket() as server:
        out = pathlib.Path(tmp) / "download.arw"
        server.bind(("127.0.0.1", 0))
        server.listen(2)
        server.settimeout(8)
        thread = threading.Thread(target=serve, args=(server, scenario, data, requests, failures, rate), daemon=True)
        thread.start()
        p = subprocess.run([binary, str(server.getsockname()[1]), str(out), scenario, mode],
                           text=True, capture_output=True, timeout=28+(length/1_000_000/rate if rate else 0))
        thread.join(2)
        assert not failures and not thread.is_alive(), (failures, p.stdout, p.stderr[:1500])
        print(p.stdout.strip(), flush=True)
        assert p.returncode == 0 and requests, (scenario, p.returncode, p.stderr[:1500])
        if scenario in ("cancel", "timeout", "eof", "badTx", "short", "busyPartial", "overrun", "badEnd",
                        "unknownOverrun", "badResponse", "noData", "invalidFrame", "tooMuchData", "reject", "alwaysBusy"):
            assert "REJECT " + scenario in p.stdout
            assert not list(out.parent.iterdir()), scenario
            assert len(requests) == (4 if scenario == "alwaysBusy" else 1), requests
            assert len(set(requests)) == 1
        else:
            assert list(out.parent.iterdir()) == [out]
            assert out.read_bytes() == data
            assert "OK " + scenario in p.stdout
            if scenario == "tail":
                assert requests[1] == (0, 4*MiB)
            if scenario in ("fallback", "parameter"):
                assert requests[1] == (0, 6*MiB)
            if scenario == "busy":
                assert requests[0] == requests[1]
            if scenario in ("busy", "fallback", "tail", "parameter"):
                requests = requests[1:]
            end = 0
            for offset, count in requests:
                assert offset == end
                end += min(count, 3*MiB) if scenario == "shortRange" else count
            assert end == length
            if scenario == "model" and length == 192 * MiB and mode == "continuous":
                rss = int(next(line.split()[1] for line in p.stdout.splitlines() if line.startswith("MAX_RSS ")))
                assert 0 < rss < length // 2, "receive buffers retained too long: " + str(rss)
            if mode == "compare" and scenario in ("normal", "model") and length >= 32*MiB:
                assert "无线对比 | " + str(length // (32*MiB)) + " 组" in p.stdout
    return p.stdout
if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("binary")
    parser.add_argument("scenarios", nargs="*", default=["normal","small","probe","shortRange","busy","fallback","badTx","short","badEnd","busyPartial","eof","cancel","framed","paced",
                       "tail","parameter","alwaysBusy","reject","overrun","unknownOverrun","unknown","invalidFrame",
                       "noData","badResponse","split","tooMuchData","model"])
    parser.add_argument("--mode", default="continuous", choices=["continuous","classic","compare"])
    parser.add_argument("--size", type=int, default=19*MiB + 123)
    parser.add_argument("--rate", type=float, default=0, help="synthetic MB/s, e.g. 6 or 12")
    args = parser.parse_args()
    if args.size <= 0 or args.rate < 0:
        parser.error("size must be positive and rate cannot be negative")
    for test in args.scenarios:
        check(args.binary, test, args.mode, args.size, args.rate)
