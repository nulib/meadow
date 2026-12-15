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

const MANIFEST_CONTENT_TYPE = "application/c2pa";

// The preservation bucket's lifecycle moves its objects into Intelligent-Tiering
// and, once they go unread for long enough, on to an archive tier that has to be
// restored before it can be read. A sidecar has to stay readable, so it is
// written straight to Glacier Instant Retrieval: it reads like any other object,
// and lifecycle rules can't move an object from there to Intelligent-Tiering.
const STORAGE_CLASS = "GLACIER_IR";

let credentials;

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
      const { certificate, key, tsa_url } = JSON.parse(response.SecretString);
      return certificate && key ? { certificate, key, tsaUrl: tsa_url } : null;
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

/**
 * Signs the file at `source` and stores its content credentials at `target`
 * as a sidecar manifest, leaving the file itself untouched.
 *
 * `actions` are the file's history, beginning with its `c2pa.created` action,
 * and `digitalSourceType` is the IPTC term for how it was made.
 *
 * Returns `{ location, size }`, or `{ skipped }` with the reason if this
 * environment has no signing certificate. Any failure throws.
 */
const createSidecar = async ({ source, target, mimeType, title, digitalSourceType, actions }) => {
  const signingCredentials = await getSigningCredentials();
  if (!signingCredentials) {
    console.warn("No C2PA signing certificate is configured. Skipping content credentials.");
    return { skipped: "No C2PA signing certificate is configured" };
  }

  console.info(`Creating content credentials for ${source}`);
  const { buffer: asset, contentType } = await bufferFromS3(source);

  const { manifest } = await signAsset({
    asset,
    mimeType: mimeType || contentType,
    title,
    intent: { create: digitalSourceType },
    actions: actions || [],
    output: "sidecar",
    credentials: signingCredentials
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

  return { location: target, size: manifest.length };
};

export { createSidecar };
