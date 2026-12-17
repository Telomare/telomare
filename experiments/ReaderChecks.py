"""Differential streaming checks for the arena input-reader experiment."""
import os
from pathlib import Path
import select
import subprocess as sp
import sys


def cases():
    for data in [b"", b"1", b"1\r", b"1\r\n2\n3", b" \t\r\n\n1\n\r\n2", b"1\r2\n3",
                 b'1\n"abc"\n2', b"1\n[\n2", b"1\n(1,2)\r\n2\n", b"1\r\r\n2\n",
                 b"1\n\xff\n", b"1\n2\n\xf0\x9f", b"1\n\xed\xa0\x80", b'1\n"\x80"\n2']:
        yield [], data
    for length in [128, 1024, 2048, 4096, 8192, 16384, 32768]:
        for delta in range(-4, 2):
            pad = b" " * (length + delta)
            yield [], b"1"+pad+b"\r\n2\r\n3"
            yield [], b"1\n"+pad+'"é中🍐"\r\n2'.encode()
            yield ["--input-bytes","3"], b"1\n1234"+pad+b"\r\n2"
    for n in range(1,15):
        yield ["--input-bytes",str(n)], '1\r\n"é中🍐"\r\n2'.encode()
    for flag, n, bad in [("bank-words",1,b"9"*100000),("input-bytes",2,b" " * 100000 + b"5"),
                         ("parse-slots",2,b"[1,2,3]"),("cells",8,b"[1,2,3,4,5,6]"),
                         ("output-bytes",1,b"11")]:
        yield ["--"+flag,str(n)],b"1\n"+bad+b"\r\n2\n3"


def run(cmd, mode, flags, data):
    p = sp.run(cmd+flags, input=data, capture_output=True, env=dict(os.environ,ARENA_READER=mode), timeout=5)
    # GHC annotates decode errors with the name and location of the calling IO function.
    err = b"decode failure" if b"cannot decode byte sequence" in p.stderr else p.stderr
    return p.returncode,p.stdout,err


def interactive(cmd, mode):
    p = sp.Popen(cmd+["--input-bytes","4"],stdin=sp.PIPE,stdout=sp.PIPE,stderr=sp.PIPE,
                 env=dict(os.environ,ARENA_READER=mode))
    try:
        for parts, expected in [
            ([b"1\n"], b"1\n"), ([b"2\r",b"\n"], b"3\n"),
            ([b"12345"+b" "*25000+b"\r\n", b"\xe3", b"\x80\x80", b"1\n"], b"4\n"),
            ([b"3\n"], b"7\n")]:
            for j,part in enumerate(parts):
                p.stdin.write(part)
                p.stdin.flush()
                if j+1 < len(parts) and select.select([p.stdout], [], [], 0.05)[0]:
                    raise ValueError((mode,"response before delimiter"))
            if not select.select([p.stdout], [], [], 3)[0] or os.read(p.stdout.fileno(), 128) != expected:
                raise ValueError((mode, "response before EOF", expected))
        out,err = p.communicate(timeout=5)
        if out or p.returncode != 1 or err != b"arena refused line 3 (InputLimit)\n":
            raise ValueError((mode,out,err))
    finally:
        if p.poll() is None:
            p.kill()
            p.wait()


if __name__ == "__main__":
    args = ["stream","examples/counter.surface","--backend","arena"]
    readers = [("char",[Path(sys.argv[1]),*args]),("chunk",[Path(sys.argv[-1]),*args])]
    for i,(flags,data) in enumerate(cases(),1):
        a,b = (run(cmd, mode, flags, data) for mode,cmd in readers)
        if a != b:
            raise ValueError((i,flags,len(data),a,b))
    print(i,"matching streams")
    for mode,cmd in readers:
        interactive(cmd, mode)
    print("interactive responses passed")
