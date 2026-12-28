const BASE_URL = Deno.env.get("ARIANET_BAAS_URL")!;
const ANON_KEY = Deno.env.get("ARIANET_BAAS_ANON_KEY")!;
const sleep = (ms: number) => new Promise((resolve) => setTimeout(resolve, ms));

async function rpc(name: string, args: Record<string, unknown>) {
  const response = await fetch(`${BASE_URL}/rest/v1/rpc/${name}`, {
    method: "POST",
    headers: {
      apikey: ANON_KEY,
      Authorization: `Bearer ${ANON_KEY}`,
      "Content-Type": "application/json",
    },
    body: JSON.stringify(args),
    signal: AbortSignal.timeout(1800),
  });
  const body = await response.text();
  if (!response.ok) throw new Error(`RPC ${name} failed (${response.status}): ${body.slice(0, 220)}`);
  return body ? JSON.parse(body) : null;
}

Deno.serve(async (req) => {
  if (req.method !== "POST") return new Response("Method not allowed", { status: 405 });

  const token = req.headers.get("x-daberna-worker-token") ?? "";
  if (token.length < 32) return Response.json({ ok: false, error: "worker_token_required" }, { status: 401 });

  let event: any;
  try { event = await req.json(); }
  catch { return Response.json({ ok: false, error: "invalid_json" }, { status: 400 }); }

  if (event?.schema !== "public" || event?.table !== "daberna_rooms" || event?.type !== "UPDATE") {
    return Response.json({ ok: true, ignored: "not_a_room_update" });
  }

  const room = event.record;
  const oldRoom = event.old_record;
  if (!room?.id || room.status !== "playing" || !room.next_draw_at || !room.worker_wake_at) {
    return Response.json({ ok: true, ignored: "room_not_scheduled" });
  }
  if (
    oldRoom?.status === "playing" &&
    oldRoom?.next_draw_at === room.next_draw_at &&
    oldRoom?.worker_wake_at === room.worker_wake_at
  ) {
    return Response.json({ ok: true, ignored: "schedule_unchanged" });
  }

  const args = {
    p_room_id: room.id,
    p_expected_next_draw_at: room.next_draw_at,
    p_expected_worker_wake_at: room.worker_wake_at,
    p_token: token,
  };

  const claim = await rpc("daberna_worker_claim", args);
  if (!claim?.claimed) {
    return Response.json({ ok: true, claimed: false, reason: claim?.reason ?? "duplicate" });
  }

  const waitMs = Math.max(0, Math.min(Number(claim.wait_ms) || 0, 8000));
  if (waitMs > 0) await sleep(waitMs);

  let result = await rpc("daberna_worker_tick", args);
  const retryWait = Math.max(0, Math.min(Number(result?.wait_ms) || 0, 1500));
  if (retryWait > 0) {
    await sleep(retryWait);
    result = await rpc("daberna_worker_tick", args);
  }

  return Response.json({ ok: true, result });
});
