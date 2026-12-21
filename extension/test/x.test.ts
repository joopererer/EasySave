import { readdirSync, readFileSync } from "node:fs";
import { join, dirname, basename } from "node:path";
import { fileURLToPath } from "node:url";
import { describe, expect, it } from "vitest";
import { parseX, calculateToken, calculateSignature, extractTweetId } from "../src/x";
import signatureVectors from "../../spec/test-vectors/x-syndication-signature.json";

const fixtureDir = join(
  dirname(fileURLToPath(import.meta.url)),
  "..",
  "..",
  "spec",
  "fixtures",
  "x",
);

const sourcesPath = join(
  dirname(fileURLToPath(import.meta.url)),
  "..",
  "..",
  "spec",
  "fixtures",
  "sources.json",
);

const sources = JSON.parse(readFileSync(sourcesPath, "utf-8")) as {
  x?: Record<string, string>;
};

const cases = readdirSync(fixtureDir)
  .filter((name) => name.endsWith(".json") && !name.endsWith(".expected.json"))
  .map((name) => basename(name, ".json"))
  .filter((name) => {
    try {
      readFileSync(join(fixtureDir, `${name}.expected.json`), "utf-8");
      return true;
    } catch {
      return false;
    }
  })
  .sort();

describe("x (twitter) fixtures", () => {
  it("has fixtures to test", () => {
    expect(cases.length).toBeGreaterThanOrEqual(6);
  });

  for (const name of cases) {
    it(`${name}.json matches ${name}.expected.json`, () => {
      const inputJson = readFileSync(join(fixtureDir, `${name}.json`), "utf-8");
      const expected = JSON.parse(
        readFileSync(join(fixtureDir, `${name}.expected.json`), "utf-8"),
      ) as
        | { error: { code: string; message: string } }
        | Record<string, unknown>;

      const pageUrl =
        sources.x?.[name] || `https://x.com/test/status/${name}`;

      const result = parseX(inputJson, pageUrl);

      if ("error" in expected) {
        expect(result.ok).toBe(false);
        if (!result.ok) {
          expect(result.error.code).toBe(
            (expected as { error: { code: string } }).error.code,
          );
        }
      } else {
        expect(result).toEqual({ ok: true, data: expected });
      }
    });
  }
});

describe("calculateToken", () => {
  it("calculates correct deterministic token for tweet IDs", () => {
    expect(calculateToken("2110916144072913327")).toBe("547mzovpdmp");
    expect(calculateToken("2111037737172336975")).toBe("548qraagn");
    expect(calculateToken("2111025862892269612")).toBe("547zeetmng5");
    expect(calculateToken("2110932947121668283")).toBe("547ow3ru3rw");
    expect(calculateToken("2111043031700844656")).toBe("5481cbbr5b3");
  });
});

describe("calculateSignature", () => {
  for (const [id, expected] of Object.entries(signatureVectors)) {
    it(`matches the anonymous request signature for ${id}`, () => {
      expect(calculateSignature(id)).toEqual(expected);
    });
  }
});

describe("191 syndication responses", () => {
  for (const [file, message] of [
    ["syndication_signed_2135014788677976157", "帖子已删除或不可见"],
    ["syndication_signed_2118566677374022101", "作者账号已被暂停"],
  ]) {
    it(`shows the exact unavailable message for ${file}`, () => {
      const input = readFileSync(join(fixtureDir, `${file}.json`), "utf-8");
      expect(parseX(input, sources.x![file])).toEqual({ ok: false, error: {
        code: "PRIVATE_OR_UNAVAILABLE", message,
      } });
    });
  }
  it("reports a Forbidden response even when the previous App omits HTTP status", () => {
    const file = "syndication_forbidden_2135014788677976157";
    expect(parseX(readFileSync(join(fixtureDir, `${file}.json`), "utf-8"), sources.x![file]))
      .toEqual({ ok: false, error: { code: "INVALID_PAGE", message: "X 暂时无法返回帖子内容，请稍后重试" } });
  });
});

describe("extractTweetId", () => {
  it("extracts numeric status id from x.com and twitter.com URLs", () => {
    expect(
      extractTweetId("https://x.com/Lucy_love_AI/status/2110916144072913327"),
    ).toBe("2110916144072913327");
    expect(
      extractTweetId(
        "https://twitter.com/user/status/2111025862892269612?s=20",
      ),
    ).toBe("2111025862892269612");
  });
});

describe("isGif field distinction", () => {
  it("ensures normal video has no isGif property while animated_gif has isGif: true", () => {
    const videoInput = readFileSync(join(fixtureDir, "video.json"), "utf-8");
    const videoResult = parseX(videoInput, "https://x.com/test/status/video");
    expect(videoResult.ok).toBe(true);
    if (videoResult.ok) {
      expect(videoResult.data.items[0].type).toBe("video");
      expect(videoResult.data.items[0]).not.toHaveProperty("isGif");
    }

    const gifInput = readFileSync(join(fixtureDir, "gif.json"), "utf-8");
    const gifResult = parseX(gifInput, "https://x.com/test/status/gif");
    expect(gifResult.ok).toBe(true);
    if (gifResult.ok) {
      expect(gifResult.data.items[0].type).toBe("video");
      expect(gifResult.data.items[0].isGif).toBe(true);
    }
  });
});

