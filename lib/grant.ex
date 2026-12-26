defmodule Bonfire.Data.AccessControl.Grant do
  @moduledoc """
  """

  use Needle.Pointable,
    otp_app: :bonfire_data_access_control,
    table_id: "0RANTSS0MEACCESST0ASVBJECT",
    source: "bonfire_data_access_control_grant"

  alias Bonfire.Data.AccessControl.Acl
  alias Bonfire.Data.AccessControl.Grant
  alias Bonfire.Data.AccessControl.Verb

  alias Ecto.Changeset
  alias Needle.Changesets
  alias Needle.Pointer

  pointable_schema do
    belongs_to(:acl, Acl)
    belongs_to(:subject, Pointer)
    belongs_to(:verb, Verb)
    field(:value, :boolean)
  end

  @unique_index [:acl_id, :subject_id, :verb_id]
  @cast [:acl_id, :subject_id, :verb_id, :value]
  @required @cast

  def changeset(grant \\ %Grant{}, params) do
    grant
    |> Changesets.cast(params, @cast)
    |> Changeset.validate_required(@required)
    |> Changeset.assoc_constraint(:acl)
    |> Changeset.assoc_constraint(:subject)
    |> Changeset.assoc_constraint(:verb)
    |> Changeset.unique_constraint(@unique_index,
      name: :bonfire_data_access_control_grant_unique_idx
    )
  end
end

defmodule Bonfire.Data.AccessControl.Grant.Migration do
  @moduledoc false
  use Ecto.Migration
  import Needle.Migration
  import Needle.Migration.Indexable
  alias Bonfire.Data.AccessControl.Grant

  @grant_table Grant.__schema__(:source)
  # starts with the subject so that deleting any pointer finds the grants to it (the foreign key on `subject_id`), lookups by ACL have the covering index
  @unique_index [:subject_id, :acl_id, :verb_id]
  @unique_index_name :bonfire_data_access_control_grant_unique_idx
  # what instances created before `replace_grant_unique_index/0` started with, under Ecto's default name
  @previous_unique_index [:acl_id, :subject_id, :verb_id]

  # create_grant_table/{0,1}

  defp make_grant_table(exprs) do
    quote do
      import Needle.Migration

      Needle.Migration.create_pointable_table Bonfire.Data.AccessControl.Grant do
        add_pointer(:acl_id, :strong, Bonfire.Data.AccessControl.Acl, null: false)
        add_pointer(:subject_id, :strong, Needle.Pointer, null: false)
        add_pointer(:verb_id, :strong, Bonfire.Data.AccessControl.Verb, null: false)
        Ecto.Migration.add(:value, :boolean)
        unquote_splicing(exprs)
      end
    end
  end

  defmacro create_grant_table(), do: make_grant_table([])
  defmacro create_grant_table(do: {_, _, body}), do: make_grant_table(body)

  # drop_grant_table/0

  def drop_grant_table(), do: drop_pointable_table(Grant)

  # create_grant_unique_index/{0,1}

  defp make_grant_unique_index(opts) do
    quote do
      Ecto.Migration.create_if_not_exists(
        Ecto.Migration.unique_index(
          unquote(@grant_table),
          unquote(@unique_index),
          Keyword.put_new(unquote(opts), :name, unquote(@unique_index_name))
        )
      )
    end
  end

  defmacro create_grant_unique_index(opts \\ [])
  defmacro create_grant_unique_index(opts), do: make_grant_unique_index(opts)

  def drop_grant_unique_index(opts \\ [])

  def drop_grant_unique_index(opts),
    do:
      drop_if_exists(
        unique_index(
          @grant_table,
          @unique_index,
          Keyword.put_new(opts, :name, @unique_index_name)
        )
      )

  # migrate_grant/{0,1}

  defp mg(:up) do
    quote do
      unquote(make_grant_table([]))
      unquote(make_grant_unique_index([]))
    end
  end

  defp mg(:down) do
    quote do
      Bonfire.Data.AccessControl.Grant.Migration.drop_grant_unique_index()
      Bonfire.Data.AccessControl.Grant.Migration.drop_grant_table()
    end
  end

  defmacro migrate_grant() do
    quote do
      if Ecto.Migration.direction() == :up,
        do: unquote(mg(:up)),
        else: unquote(mg(:down))
    end
  end

  defmacro migrate_grant(dir), do: mg(dir)

  @doc """
  Replaces the unique index that older instances started with, on `(acl_id, subject_id, verb_id)`, by one on the same columns that starts with the subject. Deleting any pointer looks for the grants to it (the foreign key on `subject_id`), and with no index starting with that column each delete read the whole table (8 GB, 3.8 s on a big instance). New instances get this index with the table, so this changes nothing for them.

  The old index is dropped only once the new one is built, so no duplicate can get in. An interrupted concurrent build leaves an invalid index that enforces nothing and that `IF NOT EXISTS` would skip, so one is dropped and built again.

  Limits: building reads the whole table and needs room for both indexes. On a big instance, build it by hand before upgrading, with the same name, and this skips it.
  """
  def replace_grant_unique_index do
    if invalid_index?(@unique_index_name) do
      drop_index_for_pointer(@grant_table, @unique_index, name: @unique_index_name)
    end

    create_index_for_pointer(@grant_table, @unique_index, unique: true, name: @unique_index_name)

    drop_index_for_pointer(@grant_table, @previous_unique_index)
  end

  def restore_grant_unique_index do
    create_index_for_pointer(@grant_table, @previous_unique_index, unique: true)

    drop_index_for_pointer(@grant_table, @unique_index, name: @unique_index_name)
  end

  defp invalid_index?(name) do
    %{rows: rows} =
      repo().query!(
        "SELECT 1 FROM pg_index WHERE indexrelid = to_regclass($1) AND NOT indisvalid",
        [to_string(name)]
      )

    rows != []
  end

  @covering_index [:acl_id, :verb_id, :subject_id, :value]

  def add_grant_covering_index do
    create_index_for_pointer(@grant_table, @covering_index,
      name: :bonfire_data_access_control_grant_covering_idx
    )
  end

  def drop_grant_covering_index do
    drop_if_exists(
      index(@grant_table, @covering_index, name: :bonfire_data_access_control_grant_covering_idx)
    )
  end

  @deny_index [:acl_id, :verb_id, :subject_id]
  @deny_index_name :bonfire_data_access_control_grant_deny_idx

  @doc """
  Partial index over ONLY the negative grants (`value = false`). Deny grants are a small fraction of the table (~5% observed in production vs 60M+ total rows), so a "does any matching deny exist?" probe against this index scans a near-empty structure instead of the full-size indexes, used by the direct EXISTS/NOT-EXISTS boundary check.
  """
  def add_grant_deny_index do
    create_index_for_pointer(@grant_table, @deny_index,
      where: "value = false",
      name: @deny_index_name
    )
  end

  def drop_grant_deny_index do
    drop_if_exists(index(@grant_table, @deny_index, name: @deny_index_name))
  end
end
