-- J Force Leave and Goals Tracker: private file buckets
-- lt-policies   : the leave policy PDFs. Everyone on the team can read, only Jamie uploads.
-- lt-invoices   : monthly invoices, stored as {person_id}/{yyyy-mm}-name.pdf. Jamie only, and
--                 each person can read their own folder.
-- lt-goal-files : goal documents, stored as {person_id}/name. Each person and Jamie.
-- Not yet applied to any live project.

begin;

insert into storage.buckets (id, name, public)
values ('lt-policies', 'lt-policies', false),
       ('lt-invoices', 'lt-invoices', false),
       ('lt-goal-files', 'lt-goal-files', false)
on conflict (id) do nothing;

create policy lt_policies_files_read on storage.objects for select to authenticated
  using (bucket_id = 'lt-policies' and (select lt_private.is_member()));
create policy lt_policies_files_admin on storage.objects for all to authenticated
  using (bucket_id = 'lt-policies' and (select lt_private.is_admin()))
  with check (bucket_id = 'lt-policies' and (select lt_private.is_admin()));

create policy lt_invoices_files_admin on storage.objects for all to authenticated
  using (bucket_id = 'lt-invoices' and (select lt_private.is_admin()))
  with check (bucket_id = 'lt-invoices' and (select lt_private.is_admin()));
create policy lt_invoices_files_own on storage.objects for select to authenticated
  using (bucket_id = 'lt-invoices'
         and (storage.foldername(name))[1] = (select lt_private.my_person_id())::text);

create policy lt_goal_files_own on storage.objects for all to authenticated
  using (bucket_id = 'lt-goal-files'
         and ((storage.foldername(name))[1] = (select lt_private.my_person_id())::text
              or (select lt_private.is_admin())))
  with check (bucket_id = 'lt-goal-files'
         and ((storage.foldername(name))[1] = (select lt_private.my_person_id())::text
              or (select lt_private.is_admin())));

commit;
