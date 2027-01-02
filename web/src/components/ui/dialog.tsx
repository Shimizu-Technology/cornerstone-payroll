import * as React from 'react';
import { createPortal } from 'react-dom';
import { cn } from '@/lib/utils';
import {
  isClerkOverlayElement,
  isClerkPortalRoot,
  isStepUpOverlayActive,
  onStepUpOverlayStart,
} from './dialog-overlay';

interface DialogContextValue {
  generatedTitleId: string;
  titleId: string;
  registerTitleId: (explicitId: string | null) => () => void;
}

const DialogContext = React.createContext<DialogContextValue | null>(null);

const FOCUSABLE_SELECTOR = [
  'a[href]',
  'button:not([disabled])',
  'input:not([disabled])',
  'select:not([disabled])',
  'textarea:not([disabled])',
  'iframe',
  'details > summary',
  'audio[controls]',
  'video[controls]',
  '[contenteditable]:not([contenteditable="false"])',
  '[tabindex]:not([tabindex="-1"])',
].join(',');

interface DocumentDialogState {
  backgroundInertValues: Map<HTMLElement, string | null>;
  exemptPortals: Set<HTMLElement>;
  restoreTarget: HTMLElement | null;
  observer: MutationObserver;
  unsubscribeStepUp: () => void;
  portals: Array<{ element: HTMLElement; restoreTarget: HTMLElement | null }>;
}

const documentDialogStates = new WeakMap<Document, DocumentDialogState>();

function isAppOrOpenerContainer(state: DocumentDialogState | undefined, element: HTMLElement): boolean {
  if (element.id === 'root') return true;
  if (!state) return false;
  if (state.restoreTarget && element.contains(state.restoreTarget)) return true;
  return state.portals.some(({ restoreTarget }) => Boolean(restoreTarget && element.contains(restoreTarget)));
}

function isExemptBodyChild(state: DocumentDialogState, element: HTMLElement, documentValue: Document): boolean {
  if (
    element.hasAttribute('data-dialog-portal')
    || element.hasAttribute('data-feedback-portal')
  ) {
    return true;
  }
  if (isAppOrOpenerContainer(state, element)) return false;
  if (state.exemptPortals.has(element)) return true;
  if (isClerkPortalRoot(element)) {
    state.exemptPortals.add(element);
    return true;
  }
  if (isStepUpOverlayActive(documentValue)) {
    state.exemptPortals.add(element);
    return true;
  }
  return false;
}

function uninertExemptElements(state: DocumentDialogState, documentValue: Document): void {
  state.backgroundInertValues.forEach((previousValue, element) => {
    if (isAppOrOpenerContainer(state, element)) return;
    if (state.exemptPortals.has(element) || isClerkPortalRoot(element)) {
      state.exemptPortals.add(element);
      state.backgroundInertValues.delete(element);
      if (previousValue === null) element.removeAttribute('inert');
      else element.setAttribute('inert', previousValue);
    }
  });
  // Also track any already-mounted Clerk / floating-ui portal root not yet in exemptPortals.
  Array.from(documentValue.body.children).forEach((child) => {
    if (child instanceof HTMLElement && !isAppOrOpenerContainer(state, child) && isClerkPortalRoot(child)) {
      state.exemptPortals.add(child);
    }
  });
}

function setBackgroundInert(state: DocumentDialogState, element: HTMLElement, documentValue: Document): void {
  if (isExemptBodyChild(state, element, documentValue) || state.backgroundInertValues.has(element)) return;
  state.backgroundInertValues.set(element, element.getAttribute('inert'));
  element.setAttribute('inert', '');
}

function topBodyChildOf(target: Element): HTMLElement | null {
  const body = target.ownerDocument?.body;
  if (!body) return null;
  let current: Element | null = target;
  while (current && current.parentElement !== body) {
    current = current.parentElement;
  }
  return current instanceof HTMLElement ? current : null;
}

function isTargetInExternalOverlay(state: DocumentDialogState | undefined, target: EventTarget | null): boolean {
  if (!(target instanceof Element)) return false;
  if (target.closest('[inert]')) return false;
  if (state) {
    for (const portal of state.exemptPortals) {
      if (portal.isConnected && portal.contains(target)) return true;
    }
  }
  const bodyChild = topBodyChildOf(target);
  if (!bodyChild || isAppOrOpenerContainer(state, bodyChild)) return false;
  return isClerkPortalRoot(bodyChild) || isClerkOverlayElement(target);
}

function hasLiveExternalOverlay(state: DocumentDialogState | undefined, documentValue: Document): boolean {
  if (!state) return false;
  for (const portal of state.exemptPortals) {
    if (!portal.isConnected) {
      state.exemptPortals.delete(portal);
      continue;
    }
    if (!isAppOrOpenerContainer(state, portal) && portal.childElementCount > 0) return true;
  }
  return Array.from(documentValue.body.children).some((child) => (
    child instanceof HTMLElement
    && !child.hasAttribute('data-dialog-portal')
    && !child.hasAttribute('data-feedback-portal')
    && !isAppOrOpenerContainer(state, child)
    && isClerkPortalRoot(child)
  ));
}

function updatePortalInert(state: DocumentDialogState): void {
  const topPortal = state.portals.at(-1)?.element;
  state.portals.forEach(({ element }) => {
    if (element === topPortal) element.removeAttribute('inert');
    else element.setAttribute('inert', '');
  });
}

function acquireDialog(documentValue: Document, portal: HTMLElement, restoreTarget: HTMLElement | null): void {
  let state = documentDialogStates.get(documentValue);
  if (!state) {
    const backgroundInertValues = new Map<HTMLElement, string | null>();
    const exemptPortals = new Set<HTMLElement>();
    state = {
      backgroundInertValues,
      exemptPortals,
      restoreTarget,
      portals: [],
      observer: new MutationObserver((records) => {
        records.forEach((record) => record.addedNodes.forEach((node) => {
          if (node instanceof HTMLElement) setBackgroundInert(state!, node, documentValue);
        }));
      }),
      unsubscribeStepUp: () => {},
    };
    state.unsubscribeStepUp = onStepUpOverlayStart(documentValue, () => {
      uninertExemptElements(state!, documentValue);
    });
    documentDialogStates.set(documentValue, state);
    Array.from(documentValue.body.children).forEach((element) => {
      if (element instanceof HTMLElement) setBackgroundInert(state!, element, documentValue);
    });
    state.observer.observe(documentValue.body, { childList: true });
  }
  state.portals.push({ element: portal, restoreTarget });
  updatePortalInert(state);
}

function releaseDialog(documentValue: Document, portal: HTMLElement, explicitRestoreTarget?: HTMLElement | null): void {
  const state = documentDialogStates.get(documentValue);
  if (!state) return;

  const portalIndex = state.portals.findIndex(({ element }) => element === portal);
  if (portalIndex === -1) return;
  if (portalIndex === 0 && explicitRestoreTarget?.isConnected) state.restoreTarget = explicitRestoreTarget;
  const wasTopPortal = portalIndex === state.portals.length - 1;
  const [closedPortal] = state.portals.splice(portalIndex, 1);
  if (state.portals.length > 0) {
    updatePortalInert(state);
    if (wasTopPortal) {
      const restoreTarget = explicitRestoreTarget ?? closedPortal.restoreTarget;
      const activeDialog = state.portals.at(-1)?.element.querySelector<HTMLElement>('[role="dialog"]');
      if (restoreTarget && activeDialog?.contains(restoreTarget) && !restoreTarget.closest('[inert], :disabled')) {
        restoreTarget.focus();
      }
      if (!activeDialog?.contains(documentValue.activeElement) || documentValue.activeElement?.closest(':disabled')) activeDialog?.focus();
    }
    return;
  }

  state.observer.disconnect();
  state.unsubscribeStepUp();
  state.backgroundInertValues.forEach((previousValue, element) => {
    if (previousValue === null) element.removeAttribute('inert');
    else element.setAttribute('inert', previousValue);
  });
  documentDialogStates.delete(documentValue);
  if (state.restoreTarget?.isConnected) state.restoreTarget.focus();
}

/** Choosing one of these can change a value without typing, so pressing it always counts as work. */
const CHOICE = '[role="option"], [role="switch"], [role="checkbox"], [role="radio"], [role="menuitemcheckbox"], [role="menuitemradio"]';
/** A plain button may change a value too ("Insert {Month}"), but only where there is something to fill in. */
const BUTTON = 'button, [role="button"]';
const FILLABLE = 'input:not([type="hidden"]), select, textarea, [contenteditable="true"], [role="combobox"], [role="listbox"], [role="switch"], [role="checkbox"], [role="radio"], [data-dialog-work]';
/** Work done by touch alone, such as placing a pin on a map: any press there counts. */
const WORK_AREA = '[data-dialog-work]';
/** A list where Enter or Space picks the highlighted choice, with no typing and no press. */
const CHOICE_LIST = '[role="combobox"], [role="listbox"]';

interface DialogProps {
  open: boolean;
  onOpenChange: (open: boolean) => void;
  children: React.ReactNode;
  dismissOnEscape?: boolean;
  /** right: a slide-over panel on wide screens and a full-width sheet on phones. */
  placement?: 'center' | 'left' | 'right';
  returnFocusRef?: React.RefObject<HTMLElement | null>;
  onAfterClose?: () => void;
}

export function Dialog({ open, onOpenChange, children, dismissOnEscape = true, placement = 'center', returnFocusRef, onAfterClose }: DialogProps): React.ReactElement | null {
  // Retain the portal and focus ownership until the opacity exit settles.
  // Reopening cancels removal and CSS retargets the in-flight transition.
  const [present, setPresent] = React.useState(open);
  const active = open || present;
  React.useEffect(() => {
    if (open) {
      setPresent(true);
      return;
    }
    const exit = window.setTimeout(() => setPresent(false), 120);
    return () => window.clearTimeout(exit);
  }, [open]);
  const generatedTitleId = React.useId();
  const [titleId, setTitleId] = React.useState(generatedTitleId);
  const portalRef = React.useRef<HTMLDivElement>(null);
  const onOpenChangeRef = React.useRef(onOpenChange);
  onOpenChangeRef.current = onOpenChange;
  const dismissOnEscapeRef = React.useRef(dismissOnEscape);
  dismissOnEscapeRef.current = dismissOnEscape;
  // Once someone types, changes a field, picks a choice, or presses a button in
  // a window with something to fill in (or in a window opened from it), a tap
  // outside no longer closes it, so their work isn't lost. Cancel, the X and
  // Escape still close it. Each opening starts untouched. The phone menu and
  // previews hold no work, so a tap outside always closes them.
  const touchedRef = React.useRef(false);
  React.useLayoutEffect(() => { if (open) touchedRef.current = false; }, [open]);
  const markTouched = React.useCallback(() => { touchedRef.current = true; }, []);
  const markTouchedOnPress = React.useCallback((event: React.MouseEvent<HTMLElement>): void => {
    if (!(event.target instanceof Element)) return;
    const holdsWork = (area: Element | null | undefined): boolean => Boolean(area?.querySelector(FILLABLE));
    if (event.target.closest(CHOICE)) touchedRef.current = true;
    else if (event.target.closest(BUTTON) && (holdsWork(portalRef.current) || holdsWork(event.target.closest('[data-dialog-portal]')))) touchedRef.current = true;
  }, []);
  // A pin that is dragged sends no click, so the press itself counts.
  const markTouchedOnPointerDown = React.useCallback((event: React.PointerEvent<HTMLElement>): void => {
    if (event.target instanceof Element && event.target.closest(WORK_AREA)) touchedRef.current = true;
  }, []);
  const markTouchedOnKey = React.useCallback((event: React.KeyboardEvent<HTMLElement>): void => {
    if ((event.key === 'Enter' || event.key === ' ') && event.target instanceof Element && event.target.closest(CHOICE_LIST)) touchedRef.current = true;
  }, []);
  const closeFromOutside = (): void => { if (placement === 'left' || !touchedRef.current) onOpenChange(false); };
  // A press outside lets the field blur as usual (a money field is tidied, a
  // list closes), then keeps focus on the window itself rather than the page.
  const keepFocusInWindow = (event: React.MouseEvent<HTMLElement>): void => {
    if (event.target !== event.currentTarget) return;
    // A press on the scrollbar still drags it.
    const element = event.currentTarget;
    const { offsetX, offsetY } = event.nativeEvent;
    if (element.offsetWidth > element.clientWidth && offsetX >= element.clientWidth) return;
    if (element.offsetHeight > element.clientHeight && offsetY >= element.clientHeight) return;
    event.preventDefault();
    portalRef.current?.querySelector<HTMLElement>('[role="dialog"]')?.focus({ preventScroll: true });
  };
  const registerTitleId = React.useCallback((explicitId: string | null): (() => void) => {
    const resolvedId = explicitId || generatedTitleId;
    setTitleId(resolvedId);
    return () => setTitleId((current) => current === resolvedId ? generatedTitleId : current);
  }, [generatedTitleId]);
  // An async action can disable or replace its opener while this dialog is open.
  // Resolve the caller's latest explicit target when ownership is released.
  const getReturnFocusTarget = React.useCallback((): HTMLElement | null | undefined => returnFocusRef?.current, [returnFocusRef]);
  const releaseOwnership = React.useRef<(() => void) | null>(null);

  React.useLayoutEffect(() => {
    // Run after React restores selection for this commit, so it cannot overwrite
    // the opener focus. Release still precedes passive onAfterClose handoffs.
    const release = releaseOwnership.current;
    releaseOwnership.current = null;
    release?.();
    if (!active || typeof document === 'undefined') return undefined;

    const portal = portalRef.current;
    if (!portal) return undefined;

    const previouslyFocused = getReturnFocusTarget() ?? (document.activeElement instanceof HTMLElement
      ? document.activeElement
      : null);
    acquireDialog(document, portal, previouslyFocused);

    const dialogElement = (): HTMLElement | null => portal.querySelector<HTMLElement>('[role="dialog"]');
    const focusableElements = (includeFeedback = false): HTMLElement[] => {
      const dialog = dialogElement();
      const withinDialog = dialog ? Array.from(dialog.querySelectorAll<HTMLElement>(FOCUSABLE_SELECTOR)) : [];
      const feedback = includeFeedback ? Array.from(document.querySelectorAll<HTMLElement>(`[data-feedback-portal] ${FOCUSABLE_SELECTOR.split(',').join(', [data-feedback-portal] ')}`)) : [];
      // An explicit tabindex="-1" (such as the menu's "More below" tag) stays out of the Tab cycle, as it does outside a dialog.
      return [...withinDialog, ...feedback].filter((element) => element.offsetParent !== null && !element.closest('[inert]')
        && element.getAttribute('tabindex') !== '-1');
    };
    const handleKeyDown = (event: KeyboardEvent): void => {
      const state = documentDialogStates.get(document);
      if (state?.portals.at(-1)?.element !== portal) return;
      if (
        isTargetInExternalOverlay(state, event.target)
        || isTargetInExternalOverlay(state, document.activeElement)
        || (isStepUpOverlayActive(document) && hasLiveExternalOverlay(state, document))
      ) {
        return;
      }
      if (event.key === 'Escape') {
        if (event.target instanceof HTMLElement && event.target.closest('[data-feedback-portal]')) return;
        if (!dismissOnEscapeRef.current) return;
        event.preventDefault();
        onOpenChangeRef.current(false);
        return;
      }
      if (event.key !== 'Tab') return;

      const focusable = focusableElements(true);
      if (focusable.length === 0) {
        event.preventDefault();
        dialogElement()?.focus();
        return;
      }
      const current = document.activeElement;
      const index = focusable.indexOf(current as HTMLElement);
      // Focus on something outside the cycle (a tabindex="-1" heading) moves to its neighbor, not across the dialog.
      // Feedback controls come after the dialog's, wherever their portal sits in the page.
      const dialog = dialogElement();
      const comesAfterCurrent = (element: HTMLElement): boolean => {
        if (!current) return false;
        if (dialog?.contains(current) && !dialog.contains(element)) return true;
        if (current.closest('[data-feedback-portal]') && dialog?.contains(element)) return false;
        return Boolean(current.compareDocumentPosition(element) & Node.DOCUMENT_POSITION_FOLLOWING);
      };
      const following = index >= 0 ? index + 1 : focusable.findIndex(comesAfterCurrent);
      const after = following < 0 ? focusable.length : following;
      const before = index >= 0 ? index - 1 : after - 1;
      const next = event.shiftKey ? (before < 0 ? focusable.length - 1 : before) : after % focusable.length;
      event.preventDefault();
      focusable[next]?.focus();
    };
    document.addEventListener('keydown', handleKeyDown, true);

    releaseOwnership.current = () => {
      document.removeEventListener('keydown', handleKeyDown, true);
      releaseDialog(document, portal, getReturnFocusTarget());
    };
  }, [active, getReturnFocusTarget]);

  React.useLayoutEffect(() => () => {
    const release = releaseOwnership.current;
    releaseOwnership.current = null;
    if (!release) return;
    const previousFocus = document.activeElement;
    release();
    const restoredFocus = document.activeElement;
    // Actual unmount cleanup runs before React restores selection. Repair only
    // that restoration; never replace focus chosen by a new dialog or caller.
    queueMicrotask(() => {
      if (previousFocus !== restoredFocus && document.activeElement === previousFocus
        && restoredFocus instanceof HTMLElement && restoredFocus.isConnected
        && !restoredFocus.closest('[inert]')) restoredFocus.focus();
    });
  }, []);

  React.useEffect(() => {
    const portal = portalRef.current;
    if (!portal) return;
    if (!open) {
      // Finish focused field drafts before a rapid reopen resets their values.
      // The background stays inert until the exit completes.
      const focused = document.activeElement;
      if (focused instanceof HTMLElement && portal.contains(focused)) focused.blur();
      return;
    }
    const focusFrame = window.requestAnimationFrame(() => {
      const dialog = portal.querySelector<HTMLElement>('[role="dialog"]');
      const focused = document.activeElement;
      if (isTargetInExternalOverlay(documentDialogStates.get(document), focused)) return;
      if (focused instanceof HTMLElement && focused !== dialog && dialog?.contains(focused)) return;
      // Someone already at work here (a quick type and a tap outside) keeps the focus where it is.
      if (touchedRef.current && focused === dialog) return;
      const first = dialog && Array.from(dialog.querySelectorAll<HTMLElement>(FOCUSABLE_SELECTOR))
        .find((element) => element.offsetParent !== null && !element.closest('[inert]') && element.getAttribute('tabindex') !== '-1');
      (first || dialog)?.focus();
    });
    return () => window.cancelAnimationFrame(focusFrame);
  }, [open]);

  const onAfterCloseRef = React.useRef(onAfterClose);
  React.useLayoutEffect(() => { onAfterCloseRef.current = onAfterClose; }, [onAfterClose]);
  const previouslyActive = React.useRef(active);
  React.useEffect(() => {
    // Focus ownership has already been released by the effect cleanup above.
    if (!active && previouslyActive.current) onAfterCloseRef.current?.();
    previouslyActive.current = active;
  }, [active]);

  if (!active) return null;

  if (typeof document === 'undefined') {
    return null;
  }

  return createPortal(
    <DialogContext.Provider value={{ generatedTitleId, titleId, registerTitleId }}>
    <div ref={portalRef} data-dialog-portal data-state={open ? 'open' : 'closed'} className="fixed inset-0 z-[100]"
      onChangeCapture={markTouched} onInputCapture={markTouched} onClickCapture={markTouchedOnPress} onPointerDownCapture={markTouchedOnPointerDown} onKeyDownCapture={markTouchedOnKey}>
      <div
        data-dialog-backdrop
        className="dialog-backdrop absolute inset-0 bg-black/55"
        onMouseDown={keepFocusInWindow}
        onClick={closeFromOutside}
      />

      <div className={cn('relative z-10 h-full', placement === 'left' ? 'pointer-events-none flex items-stretch' : placement === 'right' ? 'pointer-events-none flex items-stretch justify-end' : 'overflow-y-auto overscroll-contain p-4 pb-[max(1rem,env(safe-area-inset-bottom))] sm:p-6')}
        onMouseDown={keepFocusInWindow} onClick={(event) => { if (event.target === event.currentTarget) closeFromOutside(); }}>
        {placement === 'left' ? <div className="pointer-events-auto h-full w-[86vw] max-w-[320px]">{children}</div>
          : placement === 'right' ? <div className="pointer-events-auto h-full w-full sm:max-w-xl lg:max-w-2xl">{children}</div> : (
          <div className="flex min-h-full items-end justify-center py-0 sm:items-center sm:py-4 [&:has(.dialog-center-mobile)]:items-center [&:has(.dialog-top)]:items-start [&:has(.dialog-top)]:pt-8 sm:[&:has(.dialog-top)]:pt-12"
            onMouseDown={keepFocusInWindow} onClick={(event) => { if (event.target === event.currentTarget) closeFromOutside(); }}>
            <div className="relative w-full max-w-lg [&:has(.dialog-wide)]:max-w-7xl [&:has(.dialog-full)]:max-w-none">{children}</div>
          </div>
        )}
      </div>
    </div>
    </DialogContext.Provider>,
    document.body
  );
}

interface DialogContentProps extends React.HTMLAttributes<HTMLDivElement> {
  children: React.ReactNode;
  variant?: 'default' | 'drawer';
}

export function DialogContent({
  className,
  children,
  variant = 'default',
  ...props
}: DialogContentProps) {
  const context = React.useContext(DialogContext);
  const isFullyRoundedDialog = typeof className === 'string'
    && (className.includes('dialog-top') || className.includes('dialog-center-mobile'));

  return (
    <div
      role="dialog"
      aria-modal="true"
      aria-labelledby={props['aria-labelledby'] || (props['aria-label'] ? undefined : context?.titleId)}
      tabIndex={-1}
      className={cn(
        'dialog-panel bg-white',
        variant === 'drawer'
          ? 'relative flex h-full w-full overflow-y-auto'
          : cn('mx-0 max-h-[92dvh] scroll-pb-24 overflow-y-auto p-4 shadow-lg sm:mx-4 sm:p-6', isFullyRoundedDialog ? 'rounded-3xl' : 'rounded-t-3xl rounded-b-none sm:rounded-lg'),
        className
      )}
      {...props}
    >
      {children}
    </div>
  );
}

export function DialogHeader({
  className,
  ...props
}: React.HTMLAttributes<HTMLDivElement>) {
  return (
    <div
      className={cn('flex flex-col space-y-1.5 text-center sm:text-left', className)}
      {...props}
    />
  );
}

export function DialogTitle({
  className,
  id,
  ...props
}: React.HTMLAttributes<HTMLHeadingElement>) {
  const context = React.useContext(DialogContext);
  const resolvedId = id || context?.generatedTitleId;
  const registerTitleId = context?.registerTitleId;
  React.useLayoutEffect(() => registerTitleId?.(id || null), [id, registerTitleId]);
  return (
    <h2
      id={resolvedId}
      className={cn('text-lg font-semibold leading-none tracking-tight', className)}
      {...props}
    />
  );
}

// Base Tailwind text-color classes (e.g. text-neutral-300, text-white/80, text-[#fff], !text-rose-100).
// Sizes (text-sm), alignment (text-left), opacity-only (text-opacity-50) and responsive variants (sm:text-*) don't count.
const NAMED_TEXT_COLOR = /^(white|black|inherit|current|transparent)(\/(\d+|\[[^\]]+\]))?$/;
const SHADED_TEXT_COLOR = /^(?!opacity-)[a-z]+-\d{2,3}(\/(\d+|\[[^\]]+\]))?$/;
const ARBITRARY_TEXT_COLOR = /^\[(#[0-9a-fA-F]{3,8}|(rgb|rgba|hsl|hsla|oklch|oklab|hwb|lab|lch|color-mix)\([^)]+\)|color:[^\]]+)\](\/(\d+|\[[^\]]+\]))?$/;

function hasBaseTextColor(className?: string): boolean {
  if (!className) return false;
  return className.trim().split(/\s+/).some((rawToken) => {
    if (!rawToken) return false;
    // Variant-prefixed classes (e.g. sm:text-neutral-300) only apply inside the variant,
    // so keep the base default color outside it.
    if (rawToken.includes(':') && !rawToken.startsWith('text-[') && !rawToken.startsWith('!text-[')) return false;
    const token = rawToken.startsWith('!') ? rawToken.slice(1) : rawToken;
    if (!token.startsWith('text-')) return false;
    const value = token.slice('text-'.length);
    return NAMED_TEXT_COLOR.test(value) || SHADED_TEXT_COLOR.test(value) || ARBITRARY_TEXT_COLOR.test(value);
  });
}

export function DialogDescription({
  className,
  ...props
}: React.HTMLAttributes<HTMLParagraphElement>) {
  // cn doesn't merge conflicting classes, and the stylesheet would let the
  // default grey win over a lighter color on a dark header. A caller's base
  // color replaces the default instead.
  return (
    <p
      className={cn('text-sm', !hasBaseTextColor(className) && 'text-neutral-600', className)}
      {...props}
    />
  );
}

export function DialogFooter({
  className,
  ...props
}: React.HTMLAttributes<HTMLDivElement>) {
  return (
    <div
      className={cn(
        'flex flex-col-reverse sm:flex-row sm:justify-end sm:space-x-2 pt-4',
        className
      )}
      {...props}
    />
  );
}
