<!-- A provider's brand mark: its own colors, or the text color if it has one. -->
<script lang="ts">
  import { providerMark } from "./marks.js";

  let { kind, label }: { kind: string; label: string } = $props();
  let mark = $derived(providerMark(kind));
</script>

{#if mark}
  <span class="mark" role="img" aria-label={label}>{@html mark}</span>
{/if}

<style>
  .mark {
    display: inline-flex;
    align-items: center;
    flex-shrink: 0;
    color: var(--text-primary);
  }

  .mark :global(svg) {
    display: block;
    width: 20px;
    height: 20px;
  }
</style>
