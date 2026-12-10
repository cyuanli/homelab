# Embeddings

Keeps `intfloat/multilingual-e5-large` (fastembed's ONNX export `Qdrant/multilingual-e5-large-onnx`)
loaded on `cyl-mitx` (remote site, tolerates `homelab/remote`) so Hermes's `semindex.py` doesn't load 2.1GB into its own pod for every
search and update. Same fastembed/onnxruntime versions as Hermes's venv, so vectors match the
existing index (checked: cosine 1.000000 against stored chunks). Bump them together with Hermes's.

If this server is down, `semindex.py update` skips the run and `search` loads the model locally.
A local load in `update` got the Hermes pod evicted every hour on cyl-homelab.

In-cluster only: `http://embeddings.ai.svc:8080`, no auth.

```bash
# POST /embed {"inputs": [str, ...] | str} -> [[float x1024], ...]; GET /health
curl -s embeddings.ai.svc:8080/embed -H 'Content-Type: application/json' -d '{"inputs":["query: hello"]}'
```

e5 needs the `query: ` / `passage: ` prefix on each input; the server doesn't add it.

One query takes ~0.1s from Hermes. Bulk is CPU-bound at the 3-core limit: 16 long chunks in 40s on
mitx's Ryzen 5 2600 (42s on aspiree17's i7-6500U),
fine for the hourly incremental update but a full re-index takes hours. Requests are serialized.
Peak ~2.3Gi.

## Model files

`/srv/app-storage/embeddings` on `cyl-mitx` (hostPath, not backed up). To move nodes, refill it
on the new node first. The container runs offline (`HF_HUB_OFFLINE=1`) and waits for `/models/.ready`. To (re)fill it, copy Hermes's cache:

```bash
kubectl -n ai exec deploy/hermes -c hermes -- tar -C /opt/data/index/models -cf - --exclude=.locks . \
  | kubectl -n ai exec -i deploy/embeddings -c embeddings -- tar -C /models -xf -
kubectl -n ai exec deploy/embeddings -c embeddings -- touch /models/.ready
```

`pip install` runs at every start.
