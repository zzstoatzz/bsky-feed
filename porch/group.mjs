import {
  CompositeDidDocumentResolver,
  LocalActorResolver,
  PlcDidDocumentResolver,
  WebDidDocumentResolver,
  XrpcHandleResolver,
} from "@atcute/identity-resolver";
import { OAuthClient } from "@atcute/oauth-node-client";
import { createDidResolver, didDocumentValidator } from "@atproto-labs/did-resolver";
import { l } from "@atproto/lex-schema";
import { SpaceReader } from "@atproto/lex-space";

// Pin trusted.groups.waow.tech by identity even if the handle changes hands.
export const group = "did:plc:jrfbwvyrvlhw7opu34ilbvrd";
export const scope = "atproto space:org.atgrp.members?action=read";
const documents = new CompositeDidDocumentResolver({
  methods: { plc: new PlcDidDocumentResolver(), web: new WebDidDocumentResolver() },
});
const resolver = new LocalActorResolver({
  didDocumentResolver: documents,
  handleResolver: new XrpcHandleResolver({ serviceUrl: "https://public.api.bsky.app" }),
});
export function client(sessions) {
  return new OAuthClient({
    metadata: { redirect_uris: ["http://127.0.0.1:47861/callback"], scope },
    actorResolver: resolver,
    stores: { states: new Map(), sessions },
  });
}
import { base58btc } from "multiformats/bases/base58";

export async function memberKey(did) {
  if (!/^did:plc:[a-z2-7]{24}$/.test(did)) return null;
  const doc = await documents.resolve(did);
  if (doc.id !== did) throw Error("DID mismatch");
  const vm = doc.verificationMethod?.find((v) => v.id === did + "#atproto" && v.controller === did);
  if (!vm?.publicKeyMultibase) return null;
  const bytes = base58btc.decode(vm.publicKeyMultibase);
  // compressed secp256k1 public key
  if (bytes.length !== 35 || bytes[0] !== 231 || bytes[1] !== 1) return null;
  return { did, key: Array.from(bytes.slice(2), (b) => b.toString(16).padStart(2, "0")).join("") };
}

export async function roster(db) {
  const oauth = client({
    async get(id) {
      const row = await db.prepare("SELECT session FROM group_grant WHERE id=?").bind(id).first();
      return row ? JSON.parse(row.session) : undefined;
    },
    async set(id, s) {
      if (id !== group) throw Error("wrong group");
      await db
        .prepare("INSERT OR REPLACE INTO group_grant VALUES(?,?)")
        .bind(id, JSON.stringify(s))
        .run();
    },
    async delete(id) {
      await db.prepare("DELETE FROM group_grant WHERE id=?").bind(id).run();
    },
  });
  const members = l.space("literal:self", "org.atgrp.members", []);
  const reader = SpaceReader.openSpace(
    members,
    { authority: group },
    {
      didResolver: createDidResolver({
        didResolver: {
          async resolve(did, options) {
            if (did !== group) throw Error("wrong authority");
            const doc = didDocumentValidator.parse(await documents.resolve(did, options));
            if (doc.id !== did) throw Error("wrong document");
            return doc;
          },
        },
      }),
      delegationTokenProvider: async (_space, { signal }) => {
        const session = await oauth.restore(group);
        const q = new URLSearchParams({ space: members.spaceRefFor(group).toString() });
        const res = await session.handle("/xrpc/com.atproto.space.getDelegationToken?" + q, {
          signal,
        });
        if (!res.ok) throw Error("group delegation failed");
        const { token } = await res.json();
        if (!token) throw Error("missing delegation");
        return token;
      },
    },
  );
  const collection = "org.atgrp.membership";
  const { body } = await reader.listRecords({
    repo: group,
    collection,
    limit: 50,
    excludeValues: true,
  });
  if (body.cursor) throw Error("group exceeds MVP capacity");
  const result = [];
  for (const { rkey } of body.records) {
    // listRecords only discovers candidates. Verify each MAC before granting access.
    await reader.getRecord(collection, rkey, { repo: group });
    const member = await memberKey(rkey);
    if (member) result.push(member);
  }
  return result;
}
