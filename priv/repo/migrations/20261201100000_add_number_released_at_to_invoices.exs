defmodule PotionZeitgeist.Repo.Migrations.AddNumberReleasedAtToInvoices do
  use Ecto.Migration

  # A cancelled invoice the client never received can give its number back
  # (number_released_at), so the corrected invoice can carry it. It keeps the
  # number for the record, so numbers are unique only among the invoices that
  # did not release theirs. An invoice with a payment date keeps its number,
  # as a payment shows the client had it.
  def up do
    alter table(:invoices) do
      add :number_released_at, :utc_datetime
    end

    drop index(:invoices, [:number])
    create unique_index(:invoices, [:number], where: "number_released_at IS NULL")

    create constraint(:invoices, :invoices_number_released_only_when_cancelled,
             check: "number_released_at IS NULL OR (status = 'cancelled' AND paid_on IS NULL)"
           )
  end

  # Fails while a released number is used by another invoice, since the
  # old index allows every number once only.
  def down do
    drop constraint(:invoices, :invoices_number_released_only_when_cancelled)
    drop index(:invoices, [:number])
    create unique_index(:invoices, [:number])

    alter table(:invoices) do
      remove :number_released_at
    end
  end
end
