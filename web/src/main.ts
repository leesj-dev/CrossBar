import { mount } from "svelte";
import "./base.css";
import "./fonts.css";
import Page from "./Page.svelte";

// Chromium decodes an embedded font only after first paint; wait for the two
// faces so the wordmark and numbers do not swap in visibly.
await Promise.race([
  Promise.all([
    document.fonts.load('400 32px "Gloock"'),
    document.fonts.load('300 20px "Geist"'),
  ]),
  new Promise((resolve) => setTimeout(resolve, 1500)),
]).catch(() => undefined);

mount(Page, { target: document.getElementById("app")! });
