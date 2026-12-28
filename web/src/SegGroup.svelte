<!--
  A pill group of toggle buttons: exactly one is pressed, with a raised pill
  under it.
-->
<script lang="ts" generics="T extends string">
  interface Props {
    label: string;
    options: { value: T; label: string }[];
    value: T;
    onselect: (value: T) => void;
  }

  let { label, options, value, onselect }: Props = $props();

  let groupEl: HTMLDivElement | undefined = $state();
  let groupWidth = $state(0);
  let thumb = $state({ left: 0, width: 0 });

  $effect(() => {
    void value;
    void options;
    // Fonts loading and the wide layout's padding resize the buttons.
    void groupWidth;
    if (!groupEl) return;
    const active = groupEl.querySelector<HTMLButtonElement>('button[aria-pressed="true"]');
    if (active && active.offsetWidth > 0) {
      thumb = { left: active.offsetLeft - 3, width: active.offsetWidth };
    }
  });
</script>

<div
  class="seg"
  class:has-thumb={thumb.width > 0}
  bind:this={groupEl}
  bind:clientWidth={groupWidth}
  role="group"
  aria-label={label}
>
  {#if thumb.width > 0}
    <span
      class="thumb"
      aria-hidden="true"
      style:width={`${thumb.width}px`}
      style:transform={`translateX(${thumb.left}px)`}
    ></span>
  {/if}
  {#each options as option (option.value)}
    <button
      type="button"
      aria-pressed={option.value === value}
      onclick={() => onselect(option.value)}
    >
      {option.label}
    </button>
  {/each}
</div>

<style>
  .seg {
    position: relative;
    display: flex;
    padding: 3px;
    border-radius: 999px;
    background: var(--am-inset);
  }

  .thumb {
    position: absolute;
    top: 3px;
    bottom: 3px;
    left: 3px;
    border-radius: 999px;
    background: var(--am-seg-on);
    box-shadow: var(--am-seg-shadow);
    pointer-events: none;
    transition:
      transform 0.24s cubic-bezier(0.22, 1, 0.36, 1),
      width 0.24s cubic-bezier(0.22, 1, 0.36, 1);
  }

  button {
    position: relative;
    z-index: 1;
    border: 0;
    cursor: pointer;
    min-height: 32px;
    padding: 0 11px;
    border-radius: 999px;
    font: inherit;
    font-size: 13px;
    font-weight: 500;
    background: transparent;
    color: var(--am-muted);
    transition: color 0.18s ease;
    -webkit-tap-highlight-color: transparent;
  }

  /* 32px visible, 44px to touch. */
  button::after {
    content: "";
    position: absolute;
    inset: -6px -2px;
  }

  button[aria-pressed="true"] {
    color: var(--am-ink);
  }

  .seg:not(.has-thumb) button[aria-pressed="true"] {
    background: var(--am-seg-on);
    box-shadow: var(--am-seg-shadow);
  }

  @media (prefers-reduced-motion: reduce) {
    .thumb,
    button {
      transition: none;
    }
  }

  @media (min-width: 1280px) {
    button {
      padding: 0 14px;
    }
  }
</style>
