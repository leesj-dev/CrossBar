<!-- Asks for the code CrossBar shows on the Mac, until this phone is paired. -->
<script lang="ts">
  import type { ApiError } from "./api.js";
  import { m } from "./strings.js";

  interface Props {
    /** From the scanned address. It is sent only when the user presses Connect. */
    code: string;
    connect: (code: string) => Promise<void>;
  }

  let { code, connect }: Props = $props();

  // svelte-ignore state_referenced_locally
  let entered = $state(code);
  let connecting = $state(false);
  let error: string | null = $state(null);

  // Only Safari on iOS and iPadOS has the property. A Home Screen app keeps
  // its own cookies, so a code entered here would be lost on it.
  const inSafari = (navigator as { standalone?: boolean }).standalone === false;

  async function submit(event: SubmitEvent): Promise<void> {
    event.preventDefault();
    if (connecting) return;
    connecting = true;
    error = null;
    try {
      await connect(entered.trim());
    } catch (caught) {
      error = (caught as ApiError).message;
    } finally {
      connecting = false;
    }
  }
</script>

<form class="pairing" onsubmit={submit}>
  <h2>{m.pair_title()}</h2>
  <p>{m.pair_text()}</p>
  <div class="field">
    <input
      type="text"
      autocomplete="off"
      autocapitalize="characters"
      spellcheck="false"
      aria-label={m.pair_code()}
      placeholder={m.pair_code()}
      bind:value={entered}
    />
    <button type="submit" disabled={connecting || !entered.trim()}>
      {connecting ? m.pair_connecting() : m.pair_connect()}
    </button>
  </div>
  {#if error}<p class="error" role="alert">{error}</p>{/if}
  {#if inSafari}<p>{m.pair_home_screen()}</p>{/if}
</form>

<style>
  .pairing {
    border-radius: 28px;
    padding: 20px;
    background: var(--am-surface);
    box-shadow: var(--am-card-shadow);
    backdrop-filter: blur(18px) saturate(140%);
    -webkit-backdrop-filter: blur(18px) saturate(140%);
    display: flex;
    flex-direction: column;
    gap: 10px;
  }

  h2 {
    margin: 0;
    font-size: 20px;
    font-weight: 500;
    letter-spacing: -0.02em;
  }

  p {
    margin: 0;
    font-size: 13px;
    color: var(--am-muted);
  }

  .error {
    color: var(--am-hot);
  }

  .field {
    display: flex;
    gap: 8px;
  }

  input {
    flex: 1;
    min-width: 0;
    min-height: 44px;
    box-sizing: border-box;
    padding: 0 14px;
    border: 0;
    border-radius: 14px;
    background: var(--am-inset);
    color: var(--am-ink);
    font: inherit;
    /* 16px keeps iOS from zooming the page on focus. */
    font-size: 16px;
  }

  button {
    flex: none;
    min-height: 44px;
    padding: 0 16px;
    border: 0;
    border-radius: 14px;
    background: var(--am-ink);
    color: var(--am-on-ink);
    font: inherit;
    font-weight: 600;
    cursor: pointer;
  }

  button:disabled {
    opacity: 0.4;
    cursor: default;
  }
</style>
