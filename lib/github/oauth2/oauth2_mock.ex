defmodule BorsNG.GitHub.OAuth2Mock do
  @moduledoc """
  This is only used for development and testing.
  """

  @code "MOCK_GITHUB_AUTHORIZE_CODE"
  @url "MOCK_GITHUB_AUTHORIZE_URL"
  @token "MOCK_GITHUB_AUTHORIZE_TOKEN"
  @avatar "https://cdn.rawgit.com/notriddle/bors-ng/b9e756/icon/bors-eye.svg"

  @type t :: map
  @type tuser :: BorsNG.GitHub.User.t()

  @spec authorize_url!() :: binary
  def authorize_url! do
    "/auth/github/callback?code=#{@code}\##{@url}"
  end

  # A code other than the mock's is answered as GitHub answers a wrong code.
  # The code "MOCK_GITHUB_UNREACHABLE" fails as a request that gets no answer,
  # "MOCK_GITHUB_BAD_SECRET" as an exchange with a wrong client secret.
  @spec get_token(keyword) :: {:ok, t} | {:error, term}
  def get_token(args) do
    case args[:code] do
      @code -> {:ok, %{token: %{access_token: @token}}}
      "MOCK_GITHUB_UNREACHABLE" -> {:error, :checkout_timeout}
      "MOCK_GITHUB_BAD_SECRET" -> {:error, {:github, "incorrect_client_credentials"}}
      _ -> {:error, {:github, "bad_verification_code"}}
    end
  end

  @spec get_user!(t) :: tuser
  def get_user!(client) do
    token = client.token.access_token
    if token != @token, do: raise("Incorrect GitHub auth code: #{token}")
    %BorsNG.GitHub.User{id: 23, login: "space", avatar_url: @avatar}
  end
end
