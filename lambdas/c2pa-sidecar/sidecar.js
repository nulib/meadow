import {
  S3Client,
  GetObjectCommand,
  PutObjectCommand
} from "@aws-sdk/client-s3";
import {
  SecretsManagerClient,
  GetSecretValueCommand
} from "@aws-sdk/client-secrets-manager";
import { signAsset } from "@nulib/c2pa-signing";
import { crJson } from "./crjson.js";

const MANIFEST_CONTENT_TYPE = "application/c2pa";
const JSON_CONTENT_TYPE = "application/json";

// The preservation bucket's lifecycle moves its objects into Intelligent-Tiering
// and, once they go unread for long enough, on to an archive tier that has to be
// restored before it can be read. A sidecar has to stay readable, so it is
// written straight to Glacier Instant Retrieval: it reads like any other object,
// and lifecycle rules can't move an object from there to Intelligent-Tiering.
// The same goes for its JSON description.
const STORAGE_CLASS = "GLACIER_IR";

let credentials;

// The certificate of whoever stands behind the content, if the secret has one:
// it signs a CAWG identity assertion alongside the claim signature, which only
// says what software made the manifest. The secret may also list the roles that
// party acts in, but which role fits what we do is undecided, so none is given.
const identityFrom = ({ certificate, key, tsa_url } = {}) =>
  certificate && key ? { credentials: { certificate, key, tsaUrl: tsa_url } } : undefined;

// Fetched once per container rather than per invocation. Resolves to null if
// this environment has no signing certificate.
const getSigningCredentials = () => {
  credentials ??= (async () => {
    try {
      const secretName = `${process.env.SECRETS_PATH}/config/c2pa_cert`;
      const secretsClient = new SecretsManagerClient({});
      const response = await secretsClient.send(
        new GetSecretValueCommand({ SecretId: secretName })
      );
      const { certificate, key, tsa_url, identity } = JSON.parse(response.SecretString);
      return certificate && key
        ? { credentials: { certificate, key, tsaUrl: tsa_url }, identity: identityFrom(identity) }
        : null;
    } catch (err) {
      credentials = undefined; // retry on the next invocation
      if (err.name === "ResourceNotFoundException") return null;
      throw err;
    }
  })();
  return credentials;
};

const getS3Location = (location) => {
  const uri = new URL(location);
  return { Bucket: uri.host, Key: uri.pathname.slice(1) };
};

const s3Client = () => {
  const forcePathStyle = process.env.AWS_S3_FORCE_PATH_STYLE === "true";
  const endpoint =
    process.env.AWS_S3_ENDPOINT && process.env.AWS_S3_ENDPOINT !== ""
      ? process.env.AWS_S3_ENDPOINT
      : undefined;
  return new S3Client({ endpoint, forcePathStyle });
};

const bufferFromS3 = async (location) => {
  const { Body, ContentType } = await s3Client().send(
    new GetObjectCommand(getS3Location(location))
  );
  const bytes = await Body.transformToByteArray();
  return {
    // A view of the same memory; the asset can be large.
    buffer: Buffer.from(bytes.buffer, bytes.byteOffset, bytes.byteLength),
    contentType: ContentType
  };
};

// Stores a description of the sidecar as crJSON at `<target>.json`, for anything
// that displays content credentials without reading the sidecar itself. The
// sidecar is the credential and is already saved, so a failure here is reported
// and not thrown.
const describeSidecar = async ({ manifest, asset, mimeType, target }) => {
  const location = `${target}.json`;
  try {
    const description = JSON.stringify(await crJson(manifest, asset, mimeType));
    console.info(`Saving ${description.length} byte description to ${location}`);
    await s3Client().send(
      new PutObjectCommand({
        ...getS3Location(location),
        Body: description,
        ContentType: JSON_CONTENT_TYPE,
        StorageClass: STORAGE_CLASS
      })
    );
    return { json: location };
  } catch (err) {
    console.error(`Could not describe ${target} as crJSON`, err);
    return { jsonError: err.message || String(err) };
  }
};

/**
 * Signs the file at `source` and stores its content credentials at `target`
 * as a sidecar manifest, leaving the file itself untouched.
 *
 * `actions` are the file's history, beginning with its `c2pa.created` action,
 * and `digitalSourceType` is the IPTC term for how it was made.
 *
 * The sidecar is also described as crJSON, stored at `<target>.json`.
 *
 * Returns `{ location, size, json }`, with `jsonError` in place of `json` if
 * the description couldn't be made, or `{ skipped }` with the reason if this
 * environment has no signing certificate. Any other failure throws.
 */
const createSidecar = async ({ source, target, mimeType, title, digitalSourceType, actions }) => {
  const signing = await getSigningCredentials();
  if (!signing) {
    console.warn("No C2PA signing certificate is configured. Skipping content credentials.");
    return { skipped: "No C2PA signing certificate is configured" };
  }

  console.info(`Creating content credentials for ${source}`);
  const { buffer: asset, contentType } = await bufferFromS3(source);

  const format = mimeType || contentType;
  const { manifest } = await signAsset({
    asset,
    mimeType: format,
    title,
    intent: { create: digitalSourceType },
    actions: actions || [],
    output: "sidecar",
    credentials: signing.credentials,
    ...(signing.identity ? { identity: signing.identity } : {})
  });

  console.info(`Saving ${manifest.length} byte sidecar to ${target}`);
  await s3Client().send(
    new PutObjectCommand({
      ...getS3Location(target),
      Body: manifest,
      ContentType: MANIFEST_CONTENT_TYPE,
      StorageClass: STORAGE_CLASS
    })
  );

  const description = await describeSidecar({ manifest, asset, mimeType: format, target });

  return { location: target, size: manifest.length, ...description };
};

export { createSidecar };
