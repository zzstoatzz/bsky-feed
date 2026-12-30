import {
  CompositeDidDocumentResolver,
  LocalActorResolver,
  PlcDidDocumentResolver,
  WebDidDocumentResolver,
  XrpcHandleResolver,
} from "@atcute/identity-resolver";
import { OAuthClient } from "@atcute/oauth-node-client";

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
