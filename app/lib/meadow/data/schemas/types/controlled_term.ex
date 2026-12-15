defmodule Meadow.Data.Types.ControlledTerm do
  @moduledoc """
  Ecto.Type for converting between uri's and id, label pairs for controlled terms
  """

  use Ecto.Type
  alias Meadow.Data.ControlledTerms

  require Logger

  def embed_as(:json), do: :dump

  def type, do: :string

  def cast(uri) when is_binary(uri), do: validate(uri)
  def cast(nil), do: {:error, message: "has a nil URI"}
  def cast(%{id: id}), do: cast(id)
  def cast(%{"id" => id}), do: cast(id)
  def cast(_), do: {:error, message: "Invalid controlled term type"}

  def load(uri) when is_binary(uri), do: validate_on_load(uri)
  def load(nil), do: :error
  def load(%{id: id}), do: load(id)
  def load(%{"id" => id}), do: load(id)
  def load(_), do: :error

  def dump(uri) when is_binary(uri), do: {:ok, munge_uri(uri)}
  def dump(nil), do: :error
  def dump(%{id: id}), do: dump(id)
  def dump(%{"id" => id}), do: dump(id)
  def dump(_), do: :error

  defp validate(nil), do: {:error, message: "has a nil id"}

  defp validate(uri) do
    with id <- munge_uri(uri) do
      case ControlledTerms.fetch(id) do
        {{:ok, _}, %{label: label, variants: variants}} ->
          {:ok, %{id: id, label: label, variants: variants}}

        {:error, error} ->
          {:error, message: error}
      end
    end
  end

  defp validate_on_load(uri) do
    case validate(uri) do
      {:error, message: error} ->
        Logger.error("Error loading controlled term: #{uri}. Error: #{inspect(error)}")
        {:ok, %{id: uri, label: "", variants: []}}
      other -> other
    end
  end

  def munge_uri(id) do
    Authoritex.normalize(id) || id
  end
end
