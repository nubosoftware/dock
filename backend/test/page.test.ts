import assert from "node:assert/strict";
import type { ServerResponse } from "node:http";
import test from "node:test";
import { page, type Tone } from "../src/page.ts";

function show(status: number, title: string, body: string, tone?: Tone) {
  const got = { status: 0, headers: {} as Record<string, string>, html: "" };
  const res = {
    writeHead(s: number, h: Record<string, string>) { got.status = s; got.headers = h; return res; },
    end(s: string) { got.html = s; return res; },
  };
  page(res as unknown as ServerResponse, status, title, body, tone);
  return got;
}
const OK = 'aria-label="Success"', PROBLEM = 'aria-label="Problem"';

test("the mark says how it went, in words too", () => {
  const ok = show(200, "Computer added", "", "ok").html, form = show(200, "Add a computer", "").html, bad = show(403, "No access", "").html;
  assert.ok(ok.includes(OK) && !ok.includes(PROBLEM));
  assert.ok(!form.includes(OK) && !form.includes(PROBLEM));
  assert.ok(bad.includes(PROBLEM) && !bad.includes(OK));
});

test("the page carries the name, the title and the text", () => {
  const p = show(200, "Add <this> & go", "<p>Text</p>");
  assert.equal(p.status, 200);
  assert.ok(p.html.includes("Nubo Dock") && p.html.includes("<p>Text</p>"));
  assert.ok(!p.html.includes("<this>"), "the title is escaped");
});

test("nothing is loaded or run", () => {
  const p = show(200, "x", "", "ok");
  assert.equal(p.headers["content-security-policy"], "default-src 'none'; style-src 'unsafe-inline'; base-uri 'none'; frame-ancestors 'none'");
  assert.doesNotMatch(p.html, /<script|<img|<link|\ssrc=|@import|url\((?!#)/);
});
