// A stand-in for the c2pa-sidecar lambda, so that tests of the pipeline action
// don't sign anything. The event's title picks the outcome; an event that
// "succeeds" is saved where the test can read it back.
const fs = require("fs");
const os = require("os");
const path = require("path");

const handler = async (event, _context, _callback) => {
  switch (event.title) {
    case "fail":
      throw new Error("Signing failed");
    case "skip":
      return { skipped: "No C2PA signing certificate is configured" };
    default:
      fs.writeFileSync(
        path.join(os.tmpdir(), `${path.basename(event.target)}.json`),
        JSON.stringify(event)
      );
      return event.title === "undescribed"
        ? { location: event.target, size: 0, jsonError: "Description failed" }
        : { location: event.target, size: 0, json: `${event.target}.json` };
  }
};

module.exports = { handler };
