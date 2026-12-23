#!/bin/sh
cd "/home/fusion-ap/Strata/terminal"
exec "/home/fusion-ap/Strata/terminal/.venv/bin/python" "/home/fusion-ap/Strata/terminal/serve/server.py" "--engine" "strata" "--config" "/home/fusion-ap/Strata/terminal/strata-unsloth-ud-q6_k_xl.json" "--port" "8000" "--host" "127.0.0.1" "--api-key" "helloworld" "--open"
