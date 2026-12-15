import Component from "@glimmer/component";
import { cached, tracked } from "@glimmer/tracking";
import { action } from "@ember/object";
import { getOwner } from "@ember/owner";
import didInsert from "@ember/render-modifiers/modifiers/did-insert";
import didUpdate from "@ember/render-modifiers/modifiers/did-update";
import willDestroy from "@ember/render-modifiers/modifiers/will-destroy";
import { service } from "@ember/service";
import { ajax } from "discourse/lib/ajax";
import loadScript from "discourse/lib/load-script";
import { dismissKey, eventState, topicIdFromUrl } from "../lib/event-banner";
import NotificationBanner from "./notification-banner";

const TL_GROUPS = [10, 11, 12, 13, 14];
const TICK_MS = 30 * 1000;

// Topic events are shared between outlets so each topic is fetched once.
const topicEventRequests = new Map();

function fetchTopicEvent(topicUrl) {
  const id = topicIdFromUrl(topicUrl);
  if (!id) {
    return Promise.resolve(null);
  }
  if (!topicEventRequests.has(id)) {
    topicEventRequests.set(
      id,
      ajax(`/t/${id}.json`)
        .then((topic) => topic.post_stream?.posts?.[0]?.event ?? null)
        .catch(() => null)
    );
  }
  return topicEventRequests.get(id);
}

export default class NotificationBanners extends Component {
  @service currentUser;
  @service router;
  @service site;

  @tracked now = Date.now();
  @tracked topicEvents = {};
  @tracked dismissRevision = 0;

  splide = null;
  carouselElement = null;

  constructor() {
    super(...arguments);
    this.timer = setInterval(() => (this.now = Date.now()), TICK_MS);
    this.#loadTopicEvents();
  }

  willDestroy() {
    super.willDestroy(...arguments);
    clearInterval(this.timer);
  }

  async #loadTopicEvents() {
    const banners = [
      ...(this.args.carouselBanners ?? []),
      ...(this.args.soloBanners ?? []),
    ].filter((banner) => banner.event_topic);

    await Promise.all(
      banners.map(async (banner) => {
        const event = await fetchTopicEvent(banner.event_topic);
        if (event && !this.isDestroying && !this.isDestroyed) {
          this.topicEvents = {
            ...this.topicEvents,
            [banner.event_topic]: event,
          };
        }
      })
    );
  }

  #filterBanners(banner) {
    const currentRoute = this.router.currentRoute;
    const now = Date.now();

    return (
      !this.#adminRoute(currentRoute) &&
      this.#matchedCategory(banner, currentRoute) &&
      this.#matchedAudience(banner) &&
      this.#withinDateRange(banner, now) &&
      this.#eventNotEnded(banner) &&
      !this.#dismissed(banner)
    );
  }

  #adminRoute(currentRoute) {
    return currentRoute.name?.startsWith("admin");
  }

  // User profiles and preferences (user*, preferences*), the private message
  // lists (userPrivateMessages) and private message topics. The topic model
  // sits on a parent of the current route (topic.fromParams -> topic).
  #privateRoute(currentRoute) {
    if (/^(user|preferences)/.test(currentRoute.name ?? "")) {
      return true;
    }

    if (this.#currentTopic(currentRoute)?.archetype === "private_message") {
      return true;
    }

    for (let route = currentRoute; route; route = route.parent) {
      if (
        route.attributes?.isPrivateMessage === true ||
        route.attributes?.archetype === "private_message"
      ) {
        return true;
      }
    }
    return false;
  }

  #matchedCategory(banner, currentRoute) {
    if (
      !("selected_categories" in banner) ||
      banner.selected_categories?.length === 0
    ) {
      // Banners shown "everywhere" stay out of private areas.
      return !this.#privateRoute(currentRoute);
    }

    const categoryId = this.#currentCategoryId(currentRoute);
    if (!categoryId) {
      return false;
    }

    if (banner.selected_categories?.includes(categoryId)) {
      return true;
    }

    if (banner.include_subcategories) {
      // Walk up the ancestors so nested subcategories match too.
      for (
        let id = this.#parentCategoryId(categoryId);
        id;
        id = this.#parentCategoryId(id)
      ) {
        if (banner.selected_categories?.includes(id)) {
          return true;
        }
      }
    }

    return false;
  }

  #parentCategoryId(categoryId) {
    return this.site.categories.find((c) => c.id === categoryId)
      ?.parent_category_id;
  }

  // The category being browsed, or the category of the topic being read (the
  // topic model sits on the topic route or one of its parents).
  #currentCategoryId(currentRoute) {
    if (currentRoute.name === "discovery.category") {
      return currentRoute.attributes?.category?.id;
    }

    return this.#currentTopic(currentRoute)?.category_id ?? null;
  }

  // The loaded topic while reading one. The topic route's own model is only a
  // stub (just an id) on some navigations, so use the topic controller's.
  #currentTopic(currentRoute) {
    if (!currentRoute.name?.startsWith("topic")) {
      return null;
    }
    return getOwner(this).lookup("controller:topic")?.model;
  }

  #matchedAudience(banner) {
    // Group membership is resolved server-side (resolve_group_membership), so
    // we avoid the deprecated currentUser.groups. Trust level groups match that
    // level and above, as in core.
    if (typeof banner.user_in_enabled_groups === "boolean") {
      return banner.user_in_enabled_groups;
    }

    // Fallback for Discourse versions without resolve_group_membership.
    if (banner.enabled_groups?.length === 1 && banner.enabled_groups[0] === 0) {
      return true;
    }

    const userGroupsSet = this.currentUserGroupsSet;
    return banner.enabled_groups
      .filter((group) => group !== 0)
      .some((group) => userGroupsSet.has(group));
  }

  #withinDateRange(banner, now) {
    const startDate = banner.date_after ? Date.parse(banner.date_after) : null;
    const endDate = banner.date_before ? Date.parse(banner.date_before) : null;

    if (startDate && now < startDate) {
      return false;
    }
    if (endDate && now > endDate) {
      return false;
    }

    return true;
  }

  #eventNotEnded(banner) {
    const state = eventState(
      banner,
      this.topicEvents[banner.event_topic],
      this.now,
      settings.event_live_duration_minutes,
      settings.event_soon_minutes
    );
    return state?.phase !== "ended";
  }

  #dismissed(banner) {
    this.dismissRevision;
    if (!banner.dismissible) {
      return false;
    }
    const state = eventState(
      banner,
      this.topicEvents[banner.event_topic],
      this.now,
      settings.event_live_duration_minutes,
      settings.event_soon_minutes
    );
    return !!localStorage.getItem(dismissKey(banner, state));
  }

  @action
  bannerDismissed() {
    this.dismissRevision++;
  }

  // Splide is mounted here, not in the initializer, so carousels that render
  // after navigating (e.g. a category-scoped carousel) are mounted too.
  @action
  async mountCarousel(element) {
    this.carouselElement = element;
    await loadScript(settings.theme_uploads.splide_js);
    if (
      this.isDestroying ||
      this.isDestroyed ||
      this.carouselElement !== element
    ) {
      return;
    }
    try {
      // eslint-disable-next-line no-undef
      this.splide = new Splide(element).mount();
    } catch (e) {
      // Bad splide options shouldn't break the page; the slides stay stacked.
      // eslint-disable-next-line no-console
      console.error("Notification banners: could not mount the carousel", e);
    }
  }

  get carouselSlideIds() {
    return this.enabledCarouselBanners.map((banner) => banner.id).join(",");
  }

  // Dismissing a banner removes its slide, so the carousel has to pick up the change.
  @action
  refreshCarousel() {
    this.splide?.refresh();
  }

  @action
  destroyCarousel() {
    this.splide?.destroy();
    this.splide = null;
    this.carouselElement = null;
  }

  get #filteredCarousel() {
    return (this.args.carouselBanners ?? []).filter(
      this.#filterBanners.bind(this)
    );
  }

  get #filteredSolo() {
    return (this.args.soloBanners ?? []).filter(this.#filterBanners.bind(this));
  }

  get enabledCarouselBanners() {
    return this.#filteredCarousel.length >= 2 ? this.#filteredCarousel : [];
  }

  get enabledSoloBanners() {
    if (this.#filteredCarousel.length < 2) {
      return [...this.#filteredSolo, ...this.#filteredCarousel];
    }
    return this.#filteredSolo;
  }

  @cached
  get currentUserGroups() {
    if (!this.currentUser) {
      return [0];
    }

    const allGroups = this.currentUser.groups.map((group) => group.id);
    const tlGroups = allGroups.filter((g) => TL_GROUPS.includes(g));
    const highestTl = tlGroups.length > 0 ? [Math.max(...tlGroups)] : [];
    const nonTlGroups = allGroups.filter((group) => !tlGroups.includes(group));

    return [...highestTl, ...nonTlGroups];
  }

  @cached
  get currentUserGroupsSet() {
    return new Set(this.currentUserGroups);
  }

  <template>
    {{#if this.enabledCarouselBanners}}
      <section
        class="splide notification-banners--{{@outlet}}"
        aria-label="Notification banners"
        aria-roledescription="carousel"
        role="group"
        data-splide={{@splideOptions}}
        {{didInsert this.mountCarousel}}
        {{didUpdate this.refreshCarousel this.carouselSlideIds}}
        {{willDestroy this.destroyCarousel}}
      >
        <div class="splide__track">
          <ul class="splide__list">
            {{#each this.enabledCarouselBanners key="id" as |banner|}}
              <li class="splide__slide">
                <NotificationBanner
                  @banner={{banner}}
                  @now={{this.now}}
                  @topicEvents={{this.topicEvents}}
                  @onDismiss={{this.bannerDismissed}}
                />
              </li>
            {{/each}}
          </ul>
        </div>
      </section>
    {{/if}}

    {{#if this.enabledSoloBanners}}
      <section class="notification-banners--{{@outlet}}">
        {{#each this.enabledSoloBanners key="id" as |banner|}}
          <NotificationBanner
            @banner={{banner}}
            @now={{this.now}}
            @topicEvents={{this.topicEvents}}
            @onDismiss={{this.bannerDismissed}}
          />
        {{/each}}
      </section>
    {{/if}}
  </template>
}
