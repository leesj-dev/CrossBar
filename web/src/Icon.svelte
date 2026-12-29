<!-- The few Lucide icons the page uses. -->
<script lang="ts" module>
  const PATHS = {
    refresh: [
      "M3 12a9 9 0 0 1 9-9 9.75 9.75 0 0 1 6.74 2.74L21 8",
      "M21 3v5h-5",
      "M21 12a9 9 0 0 1-9 9 9.75 9.75 0 0 1-6.74-2.74L3 16",
      "M8 16H3v5",
    ],
    laptop: [
      "M18 5a2 2 0 0 1 2 2v8.526a2 2 0 0 0 .212.897l1.068 2.127a1 1 0 0 1-.9 1.45H3.62a1 1 0 0 1-.9-1.45l1.068-2.127A2 2 0 0 0 4 15.526V7a2 2 0 0 1 2-2z",
      "M20.054 15.987H3.946",
    ],
    chevron: ["m9 18 6-6-6-6"],
    chevronLeft: ["m15 18-6-6 6-6"],
    check: ["M20 6 9 17l-5-5"],
  };
</script>

<script lang="ts">
  interface Props {
    name: keyof typeof PATHS;
    size: number;
    stroke?: number;
  }

  let { name, size, stroke = 2 }: Props = $props();
</script>

<svg
  width={size}
  height={size}
  viewBox="0 0 24 24"
  fill="none"
  stroke="currentColor"
  stroke-width={stroke}
  stroke-linecap="round"
  stroke-linejoin="round"
  aria-hidden="true"
>
  {#each PATHS[name] as d (d)}<path {d} />{/each}
</svg>
