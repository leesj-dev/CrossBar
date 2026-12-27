<!-- Asks before a change that would end work on the Mac. -->
<script lang="ts">
  import { onMount } from "svelte";
  import type { Question } from "./store.svelte.js";
  import { m } from "./strings.js";

  interface Props {
    question: Question;
    onconfirm: () => void;
    oncancel: () => void;
  }

  let { question, onconfirm, oncancel }: Props = $props();

  let dialog: HTMLDialogElement;
  onMount(() => dialog.showModal());
</script>

<dialog
  bind:this={dialog}
  aria-labelledby="am-question-title"
  aria-describedby="am-question-message"
  onclose={oncancel}
>
  <h2 id="am-question-title">{question.title}</h2>
  <p id="am-question-message">{question.message}</p>
  <div class="buttons">
    <button type="button" onclick={oncancel}>{m.cancel()}</button>
    <button type="button" class="confirm" onclick={onconfirm}>{question.confirm}</button>
  </div>
</dialog>

<style>
  dialog {
    margin: auto;
    width: min(400px, 100vw - 32px);
    padding: 20px;
    border: 0;
    border-radius: 28px;
    background: var(--am-chip);
    box-shadow: var(--am-card-shadow);
    color: var(--am-ink);
  }

  dialog::backdrop {
    background: rgba(0, 0, 0, 0.4);
  }

  h2 {
    font-size: 20px;
    font-weight: 500;
    letter-spacing: -0.02em;
    line-height: 1.2;
  }

  p {
    margin-top: 10px;
    font-size: 14px;
    color: var(--am-muted);
  }

  .buttons {
    display: flex;
    flex-wrap: wrap;
    gap: 8px;
    margin-top: 20px;
  }

  button {
    flex: 1;
    min-height: 44px;
    padding: 0 16px;
    border-radius: 14px;
    background: var(--am-inset);
    font-size: 15px;
    font-weight: 600;
    white-space: nowrap;
  }

  .confirm {
    background: var(--am-ink);
    color: var(--am-on-ink);
  }
</style>
