### Changed
- The recipe for claiming an unowned record uses `owner = "" && @request.data.owner = @request.auth.id`. The former rule, `owner = "" && @request.auth.id != ""`, also let every signed-in user edit an unclaimed record without claiming it. If you copied it, replace it where that is not wanted.
