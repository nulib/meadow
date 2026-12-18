#!/usr/bin/env node

import "source-map-support/register.js";
import { createSidecar } from "./sidecar.js";

const handler = async (event, _context, _callback) => {
  return await createSidecar(event);
};

export { handler };
