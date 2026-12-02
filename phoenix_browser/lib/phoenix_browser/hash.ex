defmodule PhoenixBrowser.Hash do
  @moduledoc """
  Password hashing for apps that use bcrypt_elixir or argon2_elixir.

  Those are NIFs, which can't load in the browser's BEAM, so the first hash
  fails. The build replaces their `Bcrypt` and `Argon2` modules in the bundle
  with ones that hash here instead: PBKDF2-SHA512 on `:crypto`. Hashes stay in
  the visitor's own database, so they never need to match the real ones.
  """

  @iterations 100_000

  def hash(password) do
    salt = :crypto.strong_rand_bytes(16)
    "$pbkdf2-sha512$#{@iterations}$#{Base.encode64(salt)}$#{Base.encode64(derive(password, salt, @iterations))}"
  end

  def verify(password, "$pbkdf2-sha512$" <> rest) when is_binary(password) do
    with [n, salt, hash] <- String.split(rest, "$"),
         {n, ""} <- Integer.parse(n),
         {:ok, salt} <- Base.decode64(salt),
         {:ok, hash} <- Base.decode64(hash) do
      Plug.Crypto.secure_compare(derive(password, salt, n), hash)
    else
      _ -> false
    end
  end

  def verify(_password, _hash), do: false

  defp derive(password, salt, n), do: :crypto.pbkdf2_hmac(:sha512, password, salt, n, 64)

  @doc false
  # The module body that stands in for `Bcrypt` or `Argon2`: Comeonin's API.
  def stand_in do
    quote do
      @moduledoc false
      use Comeonin

      @impl Comeonin.PasswordHash
      def hash_pwd_salt(password, _opts \\ []), do: PhoenixBrowser.Hash.hash(password)

      @impl Comeonin.PasswordHash
      def verify_pass(password, hash), do: PhoenixBrowser.Hash.verify(password, hash)
    end
  end
end
