"""In the cloud the OpenAI key is not in the session: a network secret adds
it to each request on its way out (28 Dec 2026). Our code must then send no
key header of its own, not even a made-up one. A small local server stands
in for OpenAI, so nothing here is paid for."""
import json
import threading
from http.server import BaseHTTPRequestHandler, HTTPServer

import pytest

import llm_client

ANSWER = {"id": "x", "object": "chat.completion", "created": 1,
          "model": "gpt-6.1-sol",
          "choices": [{"index": 0, "finish_reason": "stop",
                       "message": {"role": "assistant",
                                   "content": '{"ok": 1}'}}],
          "usage": {"prompt_tokens": 3, "completion_tokens": 2,
                    "total_tokens": 5}}


@pytest.fixture
def openai_stand_in(monkeypatch):
    seen = []

    class Handler(BaseHTTPRequestHandler):
        def reply(self):
            self.rfile.read(int(self.headers.get("Content-Length") or 0))
            seen.append((self.path, self.headers.get("Authorization")))
            body = json.dumps(ANSWER if "chat" in self.path else
                              {"object": "list", "data": []}).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
        do_GET = do_POST = reply

        def log_message(self, *a):
            pass

    server = HTTPServer(("127.0.0.1", 0), Handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    monkeypatch.setenv("OPENAI_BASE_URL",
                       f"http://127.0.0.1:{server.server_port}/v1")
    monkeypatch.setenv("LLM_PROVIDER", "openai")
    monkeypatch.setenv("NO_PROXY", "127.0.0.1")
    monkeypatch.setattr(llm_client, "_oa_client", None)
    monkeypatch.delenv("OPENAI_API_KEY", raising=False)
    monkeypatch.delenv("OPENAI_KEY_FROM_NETWORK", raising=False)
    # these tests also run on the cloud machines, where the money guard is on
    monkeypatch.delenv("SYNTH_LAB", raising=False)
    monkeypatch.delenv("SYNTH_SPEND_FILE", raising=False)
    yield seen
    server.shutdown()


def ask():
    return llm_client.call_claude(model="claude-opus-5-5", max_tokens=50,
                                  user="hi")


def test_with_the_switch_on_no_key_header_is_sent(openai_stand_in,
                                                  monkeypatch):
    monkeypatch.setenv("OPENAI_KEY_FROM_NETWORK", "1")
    text, usage, stop = ask()
    assert json.loads(text) == {"ok": 1} and stop == "ok"
    assert openai_stand_in == [("/v1/chat/completions", None)]


def test_the_other_calls_a_run_makes_send_none_either(openai_stand_in,
                                                      monkeypatch):
    monkeypatch.setenv("OPENAI_KEY_FROM_NETWORK", "1")
    client = llm_client._openai()
    client.models.list()
    client.with_options(timeout=5, max_retries=0).models.list()
    assert [key for _, key in openai_stand_in] == [None, None]


def test_the_switch_wins_over_a_key_left_in_the_environment(openai_stand_in,
                                                            monkeypatch):
    monkeypatch.setenv("OPENAI_KEY_FROM_NETWORK", "1")
    monkeypatch.setenv("OPENAI_API_KEY", "left-over")
    ask()
    assert openai_stand_in[0][1] is None


def test_a_key_in_the_environment_is_used_as_before(openai_stand_in,
                                                    monkeypatch):
    monkeypatch.setenv("OPENAI_API_KEY", "abc")
    ask()
    assert openai_stand_in[0][1] == "Bearer abc"


@pytest.mark.parametrize("key", [None, ""])
def test_no_key_and_no_switch_stops_before_any_call(openai_stand_in,
                                                    monkeypatch, key):
    if key is not None:
        monkeypatch.setenv("OPENAI_API_KEY", key)
    with pytest.raises(RuntimeError, match="OPENAI_API_KEY.*"
                                           "OPENAI_KEY_FROM_NETWORK"):
        ask()
    assert openai_stand_in == []
