"""Local Nightfall Quest preview: FUTO Swipe Model + upstream trie beam."""
import argparse
import ctypes as c
import json
from pathlib import Path
from http.server import BaseHTTPRequestHandler, HTTPServer
import numpy as np
import torch
from executorch.runtime import Runtime

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('--runtime', type=Path, required=True)
parser.add_argument('--lexicon', type=Path, required=True)
parser.add_argument('--port', type=int, default=47951)
args = parser.parse_args()

torch.set_num_threads(1)
lib = c.CDLL(str((args.runtime / 'futo_rank.so').resolve()))
lib.init.argtypes = [c.c_char_p]
lib.init.restype = c.c_size_t
if lib.init(bytes(args.lexicon.resolve())) != 32000:
    raise SystemExit("Could not load the 32,000-word Nightfall lexicon")
lib.rank_words.argtypes = [c.c_void_p, c.c_char_p]
lib.rank_words.restype = c.c_int
program = Runtime.get().load_program(str(args.runtime / 'encoder.pte'))
encoder = program.load_method('forward')
mask = torch.zeros(1,64,dtype=torch.bool)
mask[0,:26] = True
buf = c.create_string_buffer(256)

class Handler(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def setup(self):
        super().setup()
        self.connection.settimeout(2)

    def do_POST(self):
        if self.path != '/decode':
            self.send_error(404)
            return
        try:
            n = int(self.headers.get('Content-Length','0'))
            if not 0 < n <= 24000: raise ValueError()
            body = json.loads(self.rfile.read(n))
            points = np.asarray(body['points'],dtype=np.float32)
            layout = np.asarray(body['keys'],dtype=np.float32)
            if not (points.ndim == 2 and 2 <= len(points) <= 256 and points.shape[1] == 2 and layout.shape == (26,2)): raise ValueError()
            if not (np.isfinite(points).all() and np.isfinite(layout).all()): raise ValueError()
            keys = torch.zeros(1,64,2)
            keys[0,:26] = torch.from_numpy(layout)
            dist = np.r_[0,np.cumsum(np.linalg.norm(np.diff(points,axis=0),axis=1))]
            if dist[-1] < .001: raise ValueError()
            at = np.linspace(0,dist[-1],64)
            features = np.stack([np.interp(at,dist,points[:,i]) for i in range(2)])[None].astype('float32')
            lp = encoder.execute((torch.from_numpy(features),keys,mask))[0].numpy()
            lp = np.ascontiguousarray(lp[0][:,[*range(26),64]],dtype='float32')
            count = lib.rank_words(lp.ctypes.data,buf)
            words = buf.value.decode('ascii').split() if 0 < count <= 3 else []
            payload = json.dumps({'words':words}).encode()
        except (ValueError, KeyError, TypeError, IndexError):
            self.send_error(400)
            return
        self.send_response(200)
        self.send_header('Content-Type','application/json')
        self.send_header('Content-Length',str(len(payload)))
        self.end_headers()
        self.wfile.write(payload)

with HTTPServer(('127.0.0.1', args.port), Handler) as app:
    print('FUTO Swipe preview ready on loopback',flush=True)
    app.serve_forever()
