import { expect, test, type Page } from '@playwright/test';

type Role = 'staff' | 'manager' | 'viewer';
const companyId = 97;
const employeeId = 31;
const profile = `/companies/${companyId}/employees/${employeeId}`;
const requirementLabel = 'Signed withholding election';
const demoText = 'Synthetic Harbor Finch document';
const sharedTitle = 'Harbor Finch shared demo file';
const privateTitle = 'Harbor Finch internal demo file';
const ownTitle = 'Harbor Finch earlier client upload';

async function mockDocuments(page: Page, role: Role) {
  const staff = role === 'staff';
  const userId = { staff: 1, manager: 2, viewer: 3 }[role];
  const ids = { shared: 11, private: 12, own: 13, upload: 14 };
  const makeFile = (id: number, title: string, uploadedBy: number, visible: boolean) => ({
    id, title, employee_id: employeeId, file_name: `harbor-finch-${id}.txt`, content_type: 'text/plain',
    category: 'employee_onboarding', file_size: demoText.length, created_at: '2026-11-21T02:00:00Z',
    uploaded_by_id: uploadedBy, uploaded_by_name: 'Harbor Finch Demo', visible_to_client: visible, scan_status: 'clean',
  });
  let documents = [
    makeFile(ids.shared, sharedTitle, 1, true),
    { ...makeFile(ids.private, privateTitle, 1, false), scan_status: 'pending' },
    { ...makeFile(ids.own, ownTitle, userId, true), scan_status: 'not_scanned' },
  ];
  let status: 'missing' | 'received' | 'verified' = 'missing';
  let attached: ReturnType<typeof makeFile> | undefined;
  const readiness = () => ({
    total: 1, required: 1, satisfied: Number(status === 'verified'),
    ready_for_payroll: status === 'verified', missing: status === 'verified' ? [] : [requirementLabel],
  });
  const company = { id: companyId, name: 'Harbor Finch Kitchen • Demo', active: true, client_capabilities: staff ? ['manage_client_configuration'] : [] };
  const audience = staff ? 'admin' : 'client';
  const documentsPath = staff ? '/api/v1/admin/client_documents' : '/api/v1/client/documents';
  const uploads: string[] = [];

  await page.route('**/api/v1/**', async (route) => {
    const url = new URL(route.request().url());
    const method = route.request().method();
    const path = url.pathname;
    const respond = (json: unknown) => route.fulfill({ json });
    if (path.endsWith('/auth/me')) return respond({ user: {
      id: userId, role: staff ? 'manager' : 'client', client_access_level: staff ? null : role,
      email: `${role}@harbor-finch.example.test`, name: 'Harbor Finch Demo', company_id: companyId,
      home_company_id: companyId, assigned_company_ids: [companyId],
    } });
    if (path.endsWith('/companies')) return respond({ companies: [company], current_company_id: companyId });
    if (path === `/api/v1/${audience}/employees/${employeeId}`) return respond({ data: {
      id: employeeId, company_id: companyId, first_name: 'Harbor Finch', last_name: 'Demo Worker',
      employment_type: 'hourly', status: 'active', pay_rate: 20, pay_frequency: 'biweekly', document_readiness: readiness(),
    } });
    if (path.endsWith('/document_requirements/5')) {
      expect(role).toBe('staff');
      expect(method).toBe('PATCH');
      expect(route.request().postDataJSON()).toEqual({
        document_requirement: { status: 'verified', client_document_id: ids.upload, review_note: 'Demo form reviewed', lock_version: 1 },
      });
      status = 'verified';
    }
    if (/\/document_requirements(?:\/5)?$/.test(path)) return respond({ readiness: readiness(), data: [{
      id: 5, label: requirementLabel, status, required_for_payroll: true, lock_version: status === 'missing' ? 0 : 1,
      document_attached: !!attached, client_document_id: attached?.id, document_title: attached?.title,
    }, {
      id: 6, label: 'Identity and work authorization', status: 'verified', required_for_payroll: false, lock_version: 1,
    }, {
      id: 7, label: 'Employer acknowledgement', status: 'waived', required_for_payroll: false, lock_version: 1,
    }] });
    if (path === documentsPath && method === 'GET') {
      expect(url.searchParams.get('employee_id')).toBe(String(employeeId));
      const data = documents.filter(file => staff || file.visible_to_client);
      return respond({ data, meta: { current_page: 1, total_pages: 1, total_count: data.length } });
    }
    if (path === documentsPath && method === 'POST') {
      expect(role).not.toBe('viewer');
      const payload = route.request().postData()!;
      expect(payload).toMatch(/name="employee_id"\r\n\r\n31\r\n/);
      expect(payload).toMatch(/name="requirement_id"\r\n\r\n5\r\n/);
      expect(payload).toMatch(/name="category"\r\n\r\nidentity\r\n/);
      expect(payload).toMatch(/name="files\[\]"; filename="harbor-finch-demo\.txt"/);
      if (staff) expect(payload).toMatch(/name="visible_to_client"\r\n\r\nfalse\r\n/);
      else expect(payload).not.toContain('name="visible_to_client"');
      uploads.push(payload);
      if (uploads.length === 1) return route.fulfill({ status: 422, json: { error: 'Demo upload failed. Try again.' } });
      attached = makeFile(ids.upload, 'Harbor Finch uploaded demo file', userId, !staff);
      documents = [...documents, { ...attached, category: 'identity' }];
      status = 'received';
      return respond({ data: [attached], message: 'Document uploaded successfully' });
    }
    if (path === `${documentsPath}/${ids.own}` && method === 'DELETE') {
      expect(role).toBe('manager');
      documents = documents.filter(file => file.id !== ids.own);
      return route.fulfill({ status: 204 });
    }
    if (path.startsWith(`${documentsPath}/${ids.shared}/`)) {
      return route.fulfill({
        contentType: 'text/plain', body: demoText,
        headers: {
          'Access-Control-Expose-Headers': 'Content-Disposition',
          'Content-Disposition': 'attachment; filename="harbor-finch-demo.txt"',
        },
      });
    }
    if (path.endsWith('/cable_ticket')) return route.fulfill({ status: 204 });
    return respond({ data: [], pay_stubs: [], report: { history: [], summary: {} } });
  });
  return { uploads };
}

for (const width of [390, 1440]) {
  for (const role of ['staff', 'manager', 'viewer'] as const) {
    test(`${role} uses employee profile documents at ${width}px`, async ({ page }) => {
      await page.setViewportSize({ width, height: 900 });
      await page.emulateMedia({ reducedMotion: 'reduce' });
      const { uploads } = await mockDocuments(page, role);
      const nav = page.getByRole('navigation', { name: role === 'staff' ? 'Employee workspace sections' : 'Employee profile' });
      const notice = page.getByRole('region', { name: 'Documents needed for payroll' });
      const files = page.getByRole('region', { name: 'Saved documents' });
      const checklist = page.getByRole('region', { name: 'Pay setup checklist' });

      await page.goto(`${profile}/${role === 'staff' ? 'pay-setup' : 'unknown'}`);
      if (role !== 'staff') {
        await expect(nav.getByRole('link', { name: 'Overview' })).toHaveAttribute('aria-current', 'page');
      }
      await expect(notice).toContainText(requirementLabel);
      await notice.getByRole('link', { name: 'Open documents' }).click();
      await expect(nav.getByRole('link', { name: 'Documents', exact: true })).toHaveAttribute('aria-current', 'page');
      await expect(checklist.getByText('Missing', { exact: true })).toBeVisible();
      const shared = files.getByRole('listitem').filter({ hasText: sharedTitle });
      await expect(shared.getByText('Safety check passed')).toBeVisible();
      await expect(files.getByText('Not scanned', { exact: true })).toHaveCount(0);

      if (role === 'staff') {
        const staffFile = files.getByRole('listitem').filter({ hasText: privateTitle });
        await expect(staffFile).toContainText('Staff only');
        await expect(staffFile.getByRole('button', { name: 'Download' })).toBeDisabled();
        await expect(shared).toContainText('Visible to client');
      } else {
        await expect(files.getByText(privateTitle)).toHaveCount(0);
        await expect(page.getByLabel('Visible in client portal')).toHaveCount(0);
        await expect(page.getByLabel('Readiness outcome')).toHaveCount(0);
      }

      const preview = shared.getByRole('button', { name: 'Preview' });
      await preview.click();
      const dialog = page.getByRole('dialog', { name: sharedTitle });
      await expect(dialog.getByText(demoText)).toBeVisible();
      await page.keyboard.press('Escape');
      await expect(preview).toBeFocused();
      const download = page.waitForEvent('download');
      await shared.getByRole('button', { name: 'Download' }).click();
      expect((await download).suggestedFilename()).toBe('harbor-finch-demo.txt');

      if (role === 'viewer') {
        await expect(page.getByRole('form', { name: 'Upload a document' })).toHaveCount(0);
        await expect(page.getByRole('button', { name: 'Go to upload' })).toHaveCount(0);
        await expect(files.getByRole('button', { name: /^Delete / })).toHaveCount(0);
        expect(uploads).toHaveLength(0);
      } else {
        const upload = page.getByRole('form', { name: 'Upload a document' });
        await page.getByRole('button', { name: 'Go to upload' }).click();
        await expect(upload.getByRole('heading', { name: 'Upload a document' })).toBeFocused();
        const picker = upload.getByLabel('Pay setup checklist item');
        await expect(picker.getByRole('option', { name: /Verified \(closed to uploads\)/ })).toBeDisabled();
        await expect(picker.getByRole('option', { name: /Waived with reason \(closed to uploads\)/ })).toBeDisabled();
        const input = upload.getByLabel('Files');
        await expect(input).toHaveAccessibleDescription(/PDF.*25 MB each/);
        await input.setInputFiles({
          name: 'harbor-finch-demo.txt', mimeType: 'text/plain', buffer: Buffer.from(demoText),
        });
        await picker.selectOption('5');
        expect(await input.evaluate((element: HTMLInputElement) => element.files?.item(0)?.name)).toBe('harbor-finch-demo.txt');
        await upload.getByLabel('Document type').selectOption('identity');
        if (width === 390) {
          expect(await input.evaluate((element) => getComputedStyle(element, '::file-selector-button').minHeight)).toBe('44px');
          const removeFile = upload.getByRole('button', { name: 'Remove harbor-finch-demo.txt' });
          await expect(removeFile).toHaveCSS('height', '44px');
          await expect(removeFile).toHaveCSS('width', '44px');
        }
        if (role === 'staff') {
          const visibility = upload.getByLabel('Visible in client portal');
          if (width === 390) expect((await visibility.locator('..').boundingBox())?.height).toBeGreaterThanOrEqual(44);
          await visibility.uncheck();
        }
        const submit = upload.getByRole('button', { name: 'Upload Employee Document' });
        await submit.click();
        await expect(page.getByRole('alert').filter({ hasText: 'Demo upload failed' }).first()).toBeVisible();
        await expect(upload.getByLabel('Pay setup checklist item')).toHaveValue('5');
        await submit.click();
        await expect(checklist.locator('span').filter({ hasText: /^Received — review needed$/ })).toBeVisible();
        await expect(files.getByText('Harbor Finch uploaded demo file')).toBeVisible();

        if (role === 'staff') {
          const save = checklist.getByRole('button', { name: `Save ${requirementLabel} status` });
          const review = save.locator('..');
          await review.getByLabel('Readiness outcome').selectOption('verified');
          await review.getByLabel('Review note').fill('Demo form reviewed');
          await save.click();
          await expect(checklist.getByText('Ready for payroll')).toBeVisible();
          await nav.getByRole('link', { name: 'Pay setup' }).click();
          await expect(notice).toHaveCount(0);
          await nav.getByRole('link', { name: 'Documents', exact: true }).click();
        } else {
          await expect(shared.getByRole('button', { name: /^Delete / })).toHaveCount(0);
          page.once('dialog', dialog => dialog.accept());
          await files.getByRole('button', { name: `Delete ${ownTitle}` }).click();
          await expect(files.getByText(ownTitle)).toHaveCount(0);
          await page.getByRole('link', { name: 'Edit employee' }).click();
          await expect(page.getByRole('heading', { name: 'Edit Harbor Finch Demo Worker' })).toBeVisible();
          await page.getByRole('button', { name: 'Back', exact: true }).click();
          await expect(nav.getByRole('link', { name: 'Documents', exact: true })).toHaveAttribute('aria-current', 'page');
        }

        await page.reload();
        await expect(files.getByText('Harbor Finch uploaded demo file')).toBeVisible();
        if (role === 'staff') await expect(checklist.getByText('Ready for payroll')).toBeVisible();
        else await expect(files.getByText(ownTitle)).toHaveCount(0);
      }

      expect(await page.evaluate(() => document.documentElement.scrollWidth <= window.innerWidth)).toBe(true);
      if (width === 390) await expect(preview).toHaveCSS('min-height', '44px');
    });
  }
}
